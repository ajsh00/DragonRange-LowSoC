# Task administration is only used by the GUI and the install/uninstall entry points.
function New-DrTaskXml {
    param([switch]$Disabled)
    $enabled = if ($Disabled) { 'false' } else { 'true' }
    $escapedArgs = [Security.SecurityElement]::Escape((Get-DrTaskArguments))
    $command = [Security.SecurityElement]::Escape($script:DrExe)
    return @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Author>DragonRangeLowSoC</Author>
    <Description>AMD Dragon Range automatic plugless Low-SoC power mode (MP1 0x69 on Boot / Logon / Wake / power change).</Description>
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
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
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
    <Enabled>$enabled</Enabled>
    <Hidden>false</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT1M</ExecutionTimeLimit>
    <Priority>7</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$command</Command>
      <Arguments>$escapedArgs</Arguments>
    </Exec>
  </Actions>
</Task>
"@
}

function Test-DrLegacyAction($Task) {
    return ($Task.Owned -and $Task.Arguments -eq ((Get-DrTaskArguments) -replace ' -Automatic$',''))
}

function Assert-DrTaskTarget($Task) {
    if (-not $Task.Owned -and $Task.Kind -ne 'Missing') {
        throw "Task $($Task.Kind). Cannot establish public task ownership. $($Task.Details)"
    }
    if ($Task.State -in @('2','4')) { throw 'Task is queued or running. Retry after it finishes.' }
    if ($Task.Owned -and $Task.State -notin @('1','3')) { throw 'Cannot verify current task state.' }
    if (Test-Path -LiteralPath $script:DrInstallDir) {
        $dir = Get-Item -LiteralPath $script:DrInstallDir -Force -ErrorAction Stop
        if (-not $dir.PSIsContainer -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Invalid runtime directory.'
        }
        foreach ($name in @($script:DrRuntimeFiles) + @('manual-full.utc','auto_run.log','.dragonrange')) {
            $file = Join-Path $script:DrInstallDir $name
            if (Test-Path -LiteralPath $file) {
                $entry = Get-Item -LiteralPath $file -Force -ErrorAction Stop
                if ($entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    throw "Unexpected runtime entry: $name"
                }
            }
        }
        $receipt = Get-DrReceiptKind
        if ($receipt -eq 'Invalid') {
            throw 'Invalid installation receipt. Files retained.'
        }
        if (-not $Task.Owned -and $receipt -eq 'Missing' -and
            (Get-ChildItem -LiteralPath $script:DrInstallDir -Force -ErrorAction Stop | Select-Object -First 1)) {
            throw 'Existing directory is not a recognized installation. Nothing was changed.'
        }
    }
}

function Install-DrFilesAndTask($Existing) {
    $old = @{}
    $disabled = $Existing.Kind -eq 'Disabled'
    $expectedKind = if ($disabled) { 'Disabled' } else { 'Installed' }
    $createdDir = -not [IO.Directory]::Exists($script:DrInstallDir)
    $registering = $false
    $registered = $false
    $receipt = Get-DrReceiptKind
    if ($receipt -eq 'Legacy' -or ($receipt -eq 'Missing' -and (Test-DrLegacyAction $Existing))) {
        foreach ($name in 'SoC.Common.ps1','DragonRangeSmu.cs','manual-full.utc') {
            if ([IO.File]::Exists((Join-Path $script:DrInstallDir $name))) {
                throw "File outside the previous installation: $name. Nothing was changed."
            }
        }
    } elseif ($receipt -eq 'Missing' -and $Existing.Owned -and -not $createdDir -and
        (Get-ChildItem -LiteralPath $script:DrInstallDir -Force -ErrorAction Stop | Select-Object -First 1)) {
        throw 'Installation receipt missing. Files retained.'
    }
    try {
        [void][IO.Directory]::CreateDirectory($script:DrInstallDir)
        foreach ($name in @($script:DrRuntimeFiles) + @('.dragonrange')) {
            $dst = Join-Path $script:DrInstallDir $name
            if ([IO.File]::Exists($dst)) { $old[$name] = [IO.File]::ReadAllBytes($dst) }
            else { $old[$name] = $null }
            if ($name -eq '.dragonrange') { [IO.File]::WriteAllText($dst,'DragonRangeLowSoC') }
            else { [IO.File]::Copy((Join-Path $script:DrCore $name),$dst,$true) }
        }
        $installedHash = (Get-FileHash -LiteralPath (Join-Path $script:DrInstallDir 'RyzenSMU.bin') -Algorithm SHA256 -ErrorAction Stop).Hash
        if ($installedHash -ne [DragonRangePublicSmu]::ModuleSha256) { throw 'Installed module hash mismatch.' }
        $current = Get-DrTask
        Assert-DrTaskTarget $current
        if ($current.Kind -ne $Existing.Kind -or $current.Arguments -ne $Existing.Arguments) { throw 'Task changed during install.' }
        $registering = $true
        Register-ScheduledTask -TaskName $script:DrTaskName -TaskPath '\' -Xml (New-DrTaskXml -Disabled:$disabled) -Force:([bool]$Existing.Owned) -ErrorAction Stop | Out-Null
        $registered = $true
        $registering = $false
        $after = Get-DrTask
        if ($after.Kind -ne $expectedKind -or $after.Arguments -ne (Get-DrTaskArguments)) {
            if ($after.Kind -eq 'Missing') { $registered = $false }
            throw "Registration verification failed ($($after.Kind)). Check Task Scheduler."
        }
    } catch {
        $failure = $_.Exception.Message
        if ($registering) {
            # A provider can report an error after the scheduler has committed.
            $latest = Get-DrTask
            $registered = $latest.Kind -ne 'Missing' -and
                ($latest.Kind -ne $Existing.Kind -or $latest.Arguments -ne $Existing.Arguments)
        }
        # Do not remove files under a possibly live task or change a task
        # we can no longer identify. A verified missing task is safe to undo.
        if ($registered) { throw ($failure + ' Runtime retained because the task may still reference it.') }
        $errors = @()
        foreach ($name in $old.Keys) {
            try {
                $dst = Join-Path $script:DrInstallDir $name
                if ($null -eq $old[$name]) { [IO.File]::Delete($dst) }
                else { [IO.File]::WriteAllBytes($dst,$old[$name]) }
            } catch { $errors += $_.Exception.Message }
        }
        if ($createdDir -and [IO.Directory]::Exists($script:DrInstallDir)) {
            try { [IO.Directory]::Delete($script:DrInstallDir,$false) } catch { $errors += $_.Exception.Message }
        }
        if ($errors) { $failure += ' Rollback incomplete. ' + ($errors -join ' / ') }
        throw $failure
    }
}

function Start-DrTaskTest {
    $query = @{ TaskName=$script:DrTaskName; TaskPath='\'; ErrorAction='Stop' }
    $prev = (Get-ScheduledTaskInfo @query).LastRunTime
    $start = [datetime]::Now
    $log = Join-Path $script:DrInstallDir 'auto_run.log'
    $previousWrite = [IO.File]::GetLastWriteTimeUtc($log)
    Start-ScheduledTask @query
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        Start-Sleep -Milliseconds 500
        $task = Get-ScheduledTask @query
        $info = Get-ScheduledTaskInfo @query
        if ($info.LastRunTime -le $prev -or $info.LastRunTime -lt $start.AddSeconds(-1)) { continue }
        if ($task.State -in @('Running','Queued') -or $info.LastTaskResult -in @(0x41301,0x41325)) { continue }
        if ($info.LastTaskResult -ne 0) { throw "Task returned $($info.LastTaskResult)." }
        $write = [IO.File]::GetLastWriteTimeUtc($log)
        if (-not [IO.File]::Exists($log) -or $write -eq $previousWrite -or $write -lt $start.ToUniversalTime().AddSeconds(-1)) {
            throw 'No fresh auto-task log.'
        }
        $line = Get-Content -LiteralPath $log -Tail 1 -Encoding UTF8 -ErrorAction Stop
        if ($line -notmatch '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d \| Mode=Low \| Result=(Confirmed|AlreadyLow) \|') { throw "Low was not verified. $line" }
        return
    } while ($timer.Elapsed.TotalSeconds -lt 65)
    throw 'No completed run observed within 65 seconds.'
}

function Install-DrTask {
    param([switch]$ConfirmManualTest, [switch]$RunNow)
    if (-not $ConfirmManualTest) { throw 'Confirm a successful manual Low test before installing.' }
    Invoke-DrLocked -Name 'Global\DragonRange_AutoTask' -Body {
        Invoke-DrLocked {
            $existing = Get-DrTask
            Assert-DrTaskTarget $existing
            if ($RunNow -and $existing.Kind -eq 'Disabled') { throw 'Cannot test a disabled task. No changes made.' }
            foreach ($name in $script:DrRuntimeFiles) {
                if (-not (Test-Path -LiteralPath (Join-Path $script:DrCore $name) -PathType Leaf)) { throw "Missing $name" }
            }
            $probe = Assert-DrReady
            $proof = Wait-DrMode -Target Low -Attempts 2 -ExpectedPm $probe.PmVer
            if ($proof.Outcome -ne 'Confirmed') { throw ('Fresh Low verification failed. ' + (Format-DrReading $proof.Reading)) }
            Install-DrFilesAndTask $existing
        }
        if ($RunNow) {
            try { Start-DrTaskTest }
            catch { throw ('Task registered, live test failed. ' + $_.Exception.Message) }
        }
    }
}

function Remove-DrRuntime {
    if (-not [IO.Directory]::Exists($script:DrInstallDir)) { return 'Absent' }
    $kind = Get-DrReceiptKind
    if ($kind -notin @('Current','Legacy')) { return 'No installation receipt, directory preserved' }
    # Delete only our known files. Keep the receipt until all runtime files are gone.
    $names = @($script:DrRuntimeFiles) + @('manual-full.utc','auto_run.log')
    if ($kind -eq 'Legacy') { $names = @('Set-SoCMode.ps1','RyzenSMU.bin','auto_run.log') }
    foreach ($name in $names) {
        $path = Join-Path $script:DrInstallDir $name
        if ([IO.File]::Exists($path)) { Remove-Item -LiteralPath $path -Force -ErrorAction Stop }
        if (Test-Path -LiteralPath $path) { throw "File remains: $name" }
    }
    $receipt = Join-Path $script:DrInstallDir '.dragonrange'
    if (Test-DrReceipt) { Remove-Item -LiteralPath $receipt -Force -ErrorAction Stop }
    if (Get-ChildItem -LiteralPath $script:DrInstallDir -Force -ErrorAction Stop | Select-Object -First 1) {
        return 'Runtime removed, unrelated files preserved'
    }
    [IO.Directory]::Delete($script:DrInstallDir,$false)
    if (Test-Path -LiteralPath $script:DrInstallDir) { throw 'Directory remains.' }
    return 'Removed'
}

function Uninstall-DrTask {
    param([switch]$RestoreFullAC)
    $r = [pscustomobject]@{ Task='Skipped'; Restore='Skipped'; Cleanup='Skipped'; Success=$false; Reading=$null }
    Invoke-DrLocked -Name 'Global\DragonRange_AutoTask' -Body {
        Invoke-DrLocked {
            $task = Get-DrTask
            Assert-DrTaskTarget $task
            if ($task.Owned) {
                # A recognized v1.0.0 action predates installation receipts.
                $legacy = Test-DrLegacyAction $task
                if ($legacy -and [IO.Directory]::Exists($script:DrInstallDir) -and -not (Test-DrReceipt)) {
                    [IO.File]::WriteAllText((Join-Path $script:DrInstallDir '.dragonrange'),'DragonRangeLowSoC-v1.0.0')
                }
                Unregister-ScheduledTask -TaskName $script:DrTaskName -TaskPath '\' -Confirm:$false -ErrorAction Stop
                if ((Get-DrTask).Kind -ne 'Missing') { throw 'Task removal could not be verified. Files retained.' }
                $r.Task = 'Removed'
            } else { $r.Task = 'Absent' }
            $r.Success = $true
            if ($RestoreFullAC) {
                try {
                    $full = Invoke-DrOperation -Mode Full
                    $r.Reading = $full.Reading
                    $r.Restore = $full.Outcome + ' ' + $full.Message
                    if ($full.ExitCode -ne 0 -or $full.Outcome -ne 'Confirmed') { $r.Success=$false }
                } catch { $r.Restore = 'Failed. ' + $_.Exception.Message; $r.Success=$false }
            }
            try {
                $r.Cleanup = Remove-DrRuntime
                if ($task.Owned -and $r.Cleanup -like 'No installation receipt*') { $r.Success=$false }
            }
            catch { $r.Cleanup = 'Failed. ' + $_.Exception.Message; $r.Success=$false }
        }
    }
    return $r
}
