# Shared by the GUI, CLI and the protected scheduled task. Windows PowerShell 5.1.
# A .cmd launched from PowerShell 7 can pass its own modules to Windows
# PowerShell. Resolve the native 5.1 modules first, including signature checks.
if ($PSVersionTable.PSEdition -eq 'Desktop') {
    $nativeModules = [IO.Path]::Combine($PSHOME,'Modules')
    $search = @($env:PSModulePath -split ';')
    if ($search[0] -ne $nativeModules) {
        $env:PSModulePath = (@($nativeModules) + @($search -ne $nativeModules)) -join ';'
    }
}
$script:DrCore = $PSScriptRoot
$script:DrBin = Join-Path $script:DrCore 'RyzenSMU.bin'
$script:DrTaskName = 'DragonRange_AutoLowSoC'
$script:DrInstallDir = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'DragonRangeLowSoC'
$script:DrExe = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
$script:DrRuntimeFiles = @('SoC.Common.ps1','DragonRangeSmu.cs','RyzenSMU.bin','Set-SoCMode.ps1')
$script:DrMutex = 'Global\DragonRange_SoCMode'

function Test-DrAdmin {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-DrHostRelaunch {
    return ($PSVersionTable.PSEdition -ne 'Desktop' -or
        ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess))
}

function Start-DrHost {
    param([string]$File, [string[]]$Options=@(), [switch]$Elevate, [switch]$Hidden)
    $exe = $script:DrExe
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
        $exe = Join-Path ([Environment]::GetFolderPath('Windows')) 'Sysnative\WindowsPowerShell\v1.0\powershell.exe'
    }
    $params = @{
        FilePath = $exe
        ArgumentList = @('-NoProfile','-STA','-ExecutionPolicy','Bypass','-File',('"{0}"' -f $File)) + $Options
        Wait = $true
        PassThru = $true
        ErrorAction = 'Stop'
    }
    if ($Elevate) { $params.Verb = 'RunAs' }
    if ($Hidden) { $params.WindowStyle = 'Hidden' }
    try {
        $child = Start-Process @params
        if ($null -eq $child.ExitCode) { throw 'Windows PowerShell did not return an exit code.' }
        return [int]$child.ExitCode
    } catch {
        Write-Warning $_.Exception.Message
        return 1
    }
}

function Initialize-DrBridge {
    if (-not ('DragonRangePublicSmu' -as [type])) {
        $src = [IO.File]::ReadAllText((Join-Path $script:DrCore 'DragonRangeSmu.cs'))
        Add-Type -TypeDefinition $src -Language CSharp -ErrorAction Stop
    }
}

function Invoke-DrLocked {
    param([scriptblock]$Body, [string]$Name = $script:DrMutex, [int]$Timeout = 15000)
    $lock = [Threading.Mutex]::new($false, $Name)
    $held = $false
    try {
        try { $held = $lock.WaitOne($Timeout) }
        catch [Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) { throw "Another operation is in progress ($Name)." }
        & $Body
    } finally {
        if ($held) { $lock.ReleaseMutex() }
        $lock.Dispose()
    }
}

function Get-DrDriver {
    param([switch]$Start)
    $svc = Get-Service -Name PawnIO -ErrorAction SilentlyContinue
    if (-not $svc) { throw 'PawnIO is not installed.' }
    $driver = Get-CimInstance -ClassName Win32_SystemDriver -Filter "Name='PawnIO'" -ErrorAction Stop
    if (-not $driver.PathName) { throw 'PawnIO driver path is unavailable.' }
    $path = [Environment]::ExpandEnvironmentVariables($driver.PathName.Trim().Trim('"'))
    $path = $path -replace '^\\\?\?\\', '' -replace '^\\SystemRoot\\', ($env:SystemRoot + '\')
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw 'PawnIO driver file is missing.' }
    $sig = Get-AuthenticodeSignature -LiteralPath $path -ErrorAction Stop
    if ($sig.Status -ne 'Valid' -or -not $sig.SignerCertificate -or
        $sig.SignerCertificate.Subject -notmatch '(?:^|,\s*)CN=(?:Microsoft Windows Hardware Compatibility Publisher|namazso)(?:,|$)') {
        throw 'PawnIO signature or signer check failed.'
    }
    if ($Start -and $svc.Status -ne 'Running') {
        Start-Service -Name PawnIO -ErrorAction Stop
        $svc = Get-Service -Name PawnIO -ErrorAction Stop
    }
    if ($svc.Status -ne 'Running') { throw "PawnIO status $($svc.Status)." }
    return $svc.Status.ToString()
}

function Assert-DrModule {
    Initialize-DrBridge
    if (-not (Test-Path -LiteralPath $script:DrBin -PathType Leaf)) { throw 'Missing RyzenSMU.bin.' }
    $hash = (Get-FileHash -LiteralPath $script:DrBin -Algorithm SHA256 -ErrorAction Stop).Hash
    if ($hash -ne [DragonRangePublicSmu]::ModuleSha256) { throw 'RyzenSMU.bin SHA-256 mismatch. Restore the bundled version.' }
    return $hash
}

function Test-DrMailbox([uint32]$Response) {
    return ($Response -ne 0 -and $Response -ne [uint32]::MaxValue)
}

function Test-DrChip($Probe) {
    return ($null -ne $Probe -and $Probe.CodeName -eq 28 -and ($Probe.SmuVer -shr 16) -eq 0x54)
}

function Assert-DrProbe($Probe) {
    if (-not (Test-DrChip $Probe)) {
        throw ('Unsupported CPU or SMU. CodeName={0} SmuVer=0x{1:X8}' -f $Probe.CodeName,$Probe.SmuVer)
    }
    if (-not (Test-DrMailbox $Probe.Mp1Rsp)) { throw ('MP1 mailbox unavailable (0x{0:X8}).' -f $Probe.Mp1Rsp) }
}

# Prefer the physical chassis. The Windows system type is a fallback only.
# A dock (12), unknown (2) or expansion enclosure cannot identify the host.
function Resolve-DrFormFactor {
    param([int[]]$Chassis, [int]$SystemType)
    $notebook=$false
    $other=$false
    foreach ($id in $Chassis) {
        if ($id -in @(8,9,10,14,31,32)) { $notebook=$true }
        if ($id -in @(3,4,5,6,7,11,13,15,16,23,24,25,26,27,28,29,30,33,34,35,36)) { $other=$true }
    }
    $basis='Chassis'
    if ($notebook -and $other) { $kind='Conflict' }
    elseif ($other) { $kind='NonLaptop' }
    elseif ($notebook) { $kind='Laptop' }
    else {
        $basis='SystemType'
        if ($SystemType -eq 2) { $kind='Laptop' }
        elseif ($SystemType -in @(1,4,5,6,7,8)) { $kind='NonLaptop' }
        else { $kind='Unknown'; $basis='InsufficientEvidence' }
    }
    return [pscustomobject]@{
        Kind=$kind; Basis=$basis
        Chassis=$(if ($Chassis.Count) { $Chassis -join ',' } else { '?' })
        SystemType=$SystemType
    }
}

function Get-DrPlatform {
    $cpu=$null; $device=$null; $chassis=@(); $systemType=0
    try { $cpu=Get-CimInstance -ClassName Win32_Processor -Property Name,Manufacturer -ErrorAction Stop | Select-Object -First 1 } catch {}
    $name=([string]$cpu.Name).Trim()
    $vendor=([string]$cpu.Manufacturer).Trim()
    if (-not $vendor) {
        try {
            $reg=Get-ItemProperty -LiteralPath 'HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0' -ErrorAction Stop
            $vendor=([string]$reg.VendorIdentifier).Trim()
            if (-not $name) { $name=([string]$reg.ProcessorNameString).Trim() }
        } catch {}
    }
    try {
        $device=Get-CimInstance -ClassName Win32_ComputerSystem -Property Manufacturer,Model,PCSystemType,PCSystemTypeEx -ErrorAction Stop
        $systemType=[int]$device.PCSystemTypeEx
        if (-not $systemType) { $systemType=[int]$device.PCSystemType }
    } catch {}
    try {
        $chassis=@(Get-CimInstance -ClassName Win32_SystemEnclosure -Property ChassisTypes -ErrorAction Stop |
            ForEach-Object { $_.ChassisTypes } | Where-Object { $null -ne $_ } | Sort-Object -Unique)
    } catch {}
    $form=Resolve-DrFormFactor $chassis $systemType
    return [pscustomobject]@{
        Model=("$($device.Manufacturer) $($device.Model)").Trim()
        Cpu=$name; Vendor=$vendor; Amd=($vendor -eq 'AuthenticAMD'); Form=$form
    }
}

function Format-DrForm($Form) {
    if (-not $Form) { return 'Form=Unknown' }
    return ('Form={0} Basis={1} Chassis={2} SystemType={3}' -f
        $Form.Kind,$Form.Basis,$Form.Chassis,$Form.SystemType)
}

function Get-DrHostError($Check) {
    if (-not $Check.Admin) { return 'Administrator privileges required.' }
    if (-not $Check.Vendor) { return 'CPU vendor unavailable. Recheck Windows device information.' }
    if (-not $Check.Amd) { return 'AMD Dragon Range processor required.' }
    if ($Check.Form.Kind -ne 'Laptop' -and -not $Check.ManualOverride) {
        return "Cannot confirm laptop platform. $(Format-DrForm $Check.Form)"
    }
    return ''
}

# All entry points use the same preflight. Only the GUI decorates it with advisories.
function Get-DrPreflight {
    param([switch]$SelfTest, [switch]$ManualOverride)
    $c=Get-DrPlatform
    $c | Add-Member -NotePropertyMembers @{
        ManualOverride=[bool]($ManualOverride -and -not $SelfTest)
        Admin=Test-DrAdmin; DriverError=''; ModuleError=''; Hash=''; Probe=$null; ProbeError=''
    }
    try { $c.Hash=Assert-DrModule } catch { $c.ModuleError=$_.Exception.GetBaseException().Message }
    $canProbe= -not $SelfTest -and $c.Hash -and -not $c.ModuleError -and -not (Get-DrHostError $c)
    try { [void](Get-DrDriver -Start:$canProbe) } catch { $c.DriverError=$_.Exception.GetBaseException().Message }
    if ($canProbe -and -not $c.DriverError) {
        try {
            $c.Probe=[DragonRangePublicSmu]::Probe($script:DrBin)
            Assert-DrProbe $c.Probe
        } catch { $c.ProbeError=$_.Exception.GetBaseException().Message }
    }
    return $c
}

function Get-DrBlockReason($Check) {
    $hostError=Get-DrHostError $Check
    if ($hostError) { return $hostError }
    if ($Check.ModuleError) { return $Check.ModuleError }
    if (-not $Check.Hash) { return 'Module not verified.' }
    if ($Check.DriverError) { return $Check.DriverError }
    if ($Check.ProbeError) { return $Check.ProbeError }
    if (-not $Check.Probe) { return 'Silicon probe pending.' }
    try { Assert-DrProbe $Check.Probe } catch { return $_.Exception.GetBaseException().Message }
    return ''
}

function Assert-DrReady($Check=(Get-DrPreflight)) {
    $reason=Get-DrBlockReason $Check
    if ($reason) { throw $reason }
    return $Check.Probe
}

function Get-DrAcDevice {
    try {
        $ac=Get-CimInstance -ClassName Win32_PnPEntity -Property PNPDeviceID,Present,Status,ConfigManagerErrorCode -Filter "PNPDeviceID LIKE 'ACPI\\ACPI0003\\%'" -ErrorAction Stop |
            Where-Object { $_.Present -eq $true -and $_.PNPDeviceID -like 'ACPI\ACPI0003\*' } | Select-Object -First 1
        if ($ac) { return [pscustomobject]@{InstanceId=$ac.PNPDeviceID; Status=$ac.Status; ConfigManagerErrorCode=$ac.ConfigManagerErrorCode} }
    } catch { return $null }
}

function Get-DrAdapterState($Device) {
    if (-not $Device) { return 'Unknown' }
    if ([string]$Device.ConfigManagerErrorCode -in @('CM_PROB_DISABLED','22')) { return 'Disabled' }
    if ($Device.Status -eq 'OK') { return 'OK' }
    return 'Unknown'
}

function Get-DrLineStatus {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    return [System.Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus.ToString()
}

function Get-DrPower {
    try {
        switch (Get-DrLineStatus) {
            'Online' { return 'AC' }
            'Offline' { return 'DC' }
        }
    } catch {}
    return 'Unknown'
}

function Get-DrMode($Sample) {
    if ($null -eq $Sample -or -not $Sample.KnownLayout) { return 'Unknown' }
    foreach ($field in 'SocV','SocI','SocW','CoreV','CoreI','CoreW','MiscV','MiscI','MiscW','RailSumW','Tctl','PptValue','PptLimit','TctlLimit') {
        $v = $Sample.$field
        if ($null -eq $v -or [double]::IsNaN($v) -or [double]::IsInfinity($v)) { return 'Unknown' }
    }
    if ($Sample.SocV -le 0 -or $Sample.SocV -gt 2 -or $Sample.SocI -lt 0 -or $Sample.SocW -lt 0 -or
        $Sample.CoreV -lt 0 -or $Sample.CoreI -lt 0 -or $Sample.MiscV -lt 0 -or $Sample.MiscI -lt 0) { return 'Unknown' }
    if ($Sample.SocV -le 0.95) { return 'Low' }
    return 'Full'
}

function Get-DrReading {
    param([Nullable[uint32]]$ExpectedPm)
    $r = [pscustomobject]@{ Pm=$null; Mode='Unknown'; At=$null; Error=''; LayoutFault=$false }
    try {
        $pm = [DragonRangePublicSmu]::ReadPmTable($script:DrBin)
        $r.At = [datetime]::UtcNow
        if ($null -ne $ExpectedPm -and $pm.PmVer -ne $ExpectedPm) {
            $r.LayoutFault = $true
            $r.Error = 'PM version changed (expected 0x{0:X6}, read 0x{1:X6}). Recheck the platform.' -f $ExpectedPm,$pm.PmVer
            return $r
        }
        $r.LayoutFault = -not $pm.KnownLayout
        $r.Mode = Get-DrMode $pm
        if ($r.Mode -eq 'Unknown') {
            $r.Error = 'Unknown PM layout or invalid telemetry (PMVer=0x{0:X6}).' -f $pm.PmVer
        } else { $r.Pm = $pm }
    } catch { $r.Error = $_.Exception.GetBaseException().Message }
    return $r
}

function Wait-DrMode {
    param([ValidateSet('Low','Full')]$Target, [switch]$AfterSend, [ValidateRange(2,4)][int]$Attempts = 4,
          [Nullable[uint32]]$ExpectedPm)
    if ($AfterSend) { Start-Sleep -Milliseconds 3000 }
    $hits = 0
    $samples=@()
    for ($i = 0; $i -lt $Attempts; $i++) {
        if ($i -gt 0) { Start-Sleep -Milliseconds 600 }
        $reading = Get-DrReading -ExpectedPm $ExpectedPm
        if ($reading.Mode -eq 'Unknown') {
            $samples+='?'
            $hits=0
            if ($reading.LayoutFault) { break }
            continue
        }
        if ($null -eq $ExpectedPm) { $ExpectedPm=$reading.Pm.PmVer }
        $samples+=$reading.Pm.SocV.ToString('F3',[Globalization.CultureInfo]::InvariantCulture)
        if ($reading.Mode -eq $Target) { $hits++ } else { $hits = 0 }
        if ($hits -ge 2) { break }
    }
    $outcome = if ($hits -ge 2) { 'Confirmed' }
               elseif ($reading.Mode -ne 'Unknown' -and $reading.Mode -ne $Target) { 'Mismatch' }
               else { 'Unverified' }
    return [pscustomobject]@{ Outcome=$outcome; Reading=$reading; Samples=$samples }
}

function Format-DrReading($Reading) {
    if (-not $Reading.Pm) { return "Mode unknown. $($Reading.Error)" }
    $pm = $Reading.Pm
    return ('Observed={0} SoC={1:F2}W({2:F3}V/{3:F2}A) Core={4:F2}W MISC={5:F2}W Sum={6:F2}W Tctl={7:F1}C PMVer=0x{8:X6}' -f
        $Reading.Mode,$pm.SocW,$pm.SocV,$pm.SocI,$pm.CoreW,$pm.MiscW,$pm.RailSumW,$pm.Tctl,$pm.PmVer)
}

function Get-DrTaskArguments {
    $engine = Join-Path $script:DrInstallDir 'Set-SoCMode.ps1'
    $log = Join-Path $script:DrInstallDir 'auto_run.log'
    return ('-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -Mode Low -Silent -LogFile "{1}" -Automatic' -f $engine,$log)
}

function Get-DrTaskKind($Item) {
    $expected = Get-DrTaskArguments
    if ($Item.Author -ne 'DragonRangeLowSoC' -or $Item.Account -notin @('S-1-5-18','SYSTEM','NT AUTHORITY\SYSTEM') -or
        $Item.Count -ne 1 -or $Item.Execute -ne $script:DrExe -or $Item.Arguments -notin @($expected, ($expected -replace ' -Automatic$',''))) {
        return 'Unrecognized'
    }
    if (-not $Item.Enabled) { return 'Disabled' }
    return 'Installed'
}

function Get-DrTask {
    $result = [pscustomobject]@{ Kind='Unknown'; State=''; Details=''; Arguments=''; Owned=$false }
    try {
        $service = New-Object -ComObject Schedule.Service -ErrorAction Stop
        $service.Connect()
        $folder = $service.GetFolder('\')
        try { $task = $folder.GetTask($script:DrTaskName) }
        catch {
            if ($_.Exception.GetBaseException().HResult -eq -2147024894) { $result.Kind = 'Missing'; return $result }
            throw
        }
        $definition = $task.Definition
        $action = $definition.Actions.Item(1)
        $props = @{
            Author=$definition.RegistrationInfo.Author; Account=$definition.Principal.UserId
            Count=$definition.Actions.Count; Execute=$action.Path; Arguments=$action.Arguments; Enabled=$task.Enabled
        }
        $result.Kind = Get-DrTaskKind $props
        $result.Owned = $result.Kind -in @('Installed','Disabled')
        $result.State = [string]$task.State
        $result.Arguments = $action.Arguments
        $result.Details = 'LastResult={0}' -f $task.LastTaskResult
    } catch { $result.Details = $_.Exception.GetBaseException().Message }
    return $result
}

# Stage the complete file beside its destination. Never truncate an existing
# file in place and never replace a destination that appeared after the check.
function Write-DrTextFile([string]$Path, [string[]]$Lines, [bool]$Replace) {
    $temp = Join-Path ([IO.Path]::GetDirectoryName($Path)) ([IO.Path]::GetRandomFileName())
    $stream = [IO.File]::Open($temp,'CreateNew','Write','None')
    try {
        try {
            $writer = [IO.StreamWriter]::new($stream,[Text.UTF8Encoding]::new($true))
            try { foreach ($entry in $Lines) { $writer.WriteLine($entry) } }
            finally { $writer.Dispose() }
        } finally { $stream.Dispose() }
        if ($Replace) {
            [IO.File]::Replace($temp,$Path,[System.Management.Automation.Language.NullString]::Value)
        } else { [IO.File]::Move($temp,$Path) }
    } finally {
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
}

function Test-DrOutputFile([string]$Path) {
    if ($Path -match '^[A-Za-z]:.*:|^\\\\[?.]\\|^\\\\.*:' -or
        [IO.Path]::GetFileName($Path) -match '^(?:\.dragonrange|manual-full\.utc)$|\.(?:ps1|cs|cmd|bin|exe|bat|dll)$') {
        throw 'Choose a separate output file.'
    }
    if (-not (Test-Path -LiteralPath $Path -ErrorAction Stop)) { return $false }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.Length -gt 1MB) {
        throw 'Unsupported output file. Choose a new filename.'
    }
    return $true
}

function Write-DrLog([string]$Path, [string]$Line) {
    if (-not $Path) { return }
    $Path = [IO.Path]::GetFullPath($Path)
    Invoke-DrLocked -Name ($script:DrMutex + '_Log') -Timeout 3000 -Body {
        $lines = @()
        $exists = Test-DrOutputFile $Path
        if ($exists) {
            $lines = [IO.File]::ReadAllLines($Path,[Text.UTF8Encoding]::new($false,$true))
            foreach ($entry in $lines) {
                if ($entry -notmatch '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d \| Mode=(?:Low ?|Full|Status|Probe|Platform) \| ') {
                    throw 'Existing file is not a DragonRange log. Choose a new filename.'
                }
            }
            if ($lines.Count -gt 59) { $lines = $lines[-59..-1] }
        }
        $stamp = [datetime]::Now.ToString('yyyy-MM-dd HH:mm:ss',[Globalization.CultureInfo]::InvariantCulture)
        $lines += "$stamp | " + ($Line -replace '[\r\n]+',' ')
        Write-DrTextFile $Path $lines $exists
    }
}

function Get-DrReceiptKind {
    $path = Join-Path $script:DrInstallDir '.dragonrange'
    if (-not [IO.File]::Exists($path)) { return 'Missing' }
    foreach ($entry in $script:DrInstallDir,$path) {
        if ([IO.File]::GetAttributes($entry) -band [IO.FileAttributes]::ReparsePoint) { return 'Invalid' }
    }
    if ([IO.FileInfo]::new($path).Length -le 64) {
        switch -CaseSensitive ([IO.File]::ReadAllText($path)) {
            'DragonRangeLowSoC' { return 'Current' }
            'DragonRangeLowSoC-v1.0.0' { return 'Legacy' }
        }
    }
    return 'Invalid'
}

function Test-DrReceipt {
    return (Get-DrReceiptKind) -in @('Current','Legacy')
}

function Test-DrManualPriority {
    $marker = Join-Path $script:DrInstallDir 'manual-full.utc'
    if (-not [IO.File]::Exists($marker) -or -not (Test-DrReceipt)) { return $false }
    $age = [datetime]::UtcNow - [IO.File]::GetLastWriteTimeUtc($marker)
    return ($age.TotalSeconds -ge 0 -and $age.TotalSeconds -lt 20)
}

function Set-DrManualPriority([string]$Mode) {
    if ((Get-DrReceiptKind) -ne 'Current' -or -not (Get-DrTask).Owned) { return }
    $marker = Join-Path $script:DrInstallDir 'manual-full.utc'
    $exists = [IO.File]::Exists($marker)
    if ($exists -and ([IO.File]::GetAttributes($marker) -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Invalid priority marker.'
    }
    if ($Mode -eq 'Full') { Write-DrTextFile $marker @([datetime]::UtcNow.ToString('o')) $exists }
    elseif ([IO.File]::Exists($marker)) { [IO.File]::Delete($marker) }
}

# Keep the process exit codes stable. The short ID explains where the operation stopped.
function Get-DrIssueId($Result) {
    if ($Result.ExitCode -eq 4) { return 'LOG_FAILED' }
    if ($Result.Outcome -eq 'Mismatch') { return 'TARGET_MISMATCH' }
    if ($Result.Outcome -eq 'Unverified') {
        if (-not $Result.Acknowledged) { return 'READ_FAILED' }
        if (-not $Result.Reading.Pm) { return 'VERIFY_UNAVAILABLE' }
        return 'VERIFY_UNSTABLE'
    }
    if ($Result.Outcome -ne 'Failed') { return '' }
    switch ($Result.Stage) {
        'Lock' { return 'LOCK_FAILED' }
        'Check' { return 'PREFLIGHT_FAILED' }
        'Read' { return 'READ_FAILED' }
        'Send' {
            if ($null -eq $Result.Response) { return 'SEND_ERROR' }
            if ($Result.Response -eq 0) { return 'SMU_TIMEOUT' }
            if ($Result.Response -eq [uint32]::MaxValue) { return 'INVALID_REPLY' }
            return 'SMU_NON_OK'
        }
        default { return 'OPERATION_ERROR' }
    }
}

function Format-DrIssue($Result,[string]$Lang='en') {
    if (-not $Result.Issue) { return $Result.Message }
    $tips=switch ($Result.Issue) {
        'LOCK_FAILED'        { '操作锁不可用。请等其他操作结束再检查。'; 'Operation lock unavailable. Wait for other operations to finish.' }
        'PREFLIGHT_FAILED'   { '发送前复查未通过，未发送指令。请查看检查项和日志。'; 'Preflight failed. No command sent. Review checks and log.' }
        'READ_FAILED'        { '无法读取有效数据，本次未发送模式指令。请检查遥测和 PM 表版本。'; 'No valid reading. No mode command sent. Check telemetry and PM version.' }
        'SEND_ERROR'         { '发送过程中发生异常，无法确认结果。请先查看日志并重新检测。'; 'Send error. Outcome unknown. Review the log and recheck first.' }
        'SMU_TIMEOUT'        { '等待固件回执超时。请先检查当前读数，避免连续发送。'; 'Firmware reply timed out. Check current readings before retrying.' }
        'INVALID_REPLY'      { '邮箱回执无效。请重新检测并查看驱动状态。'; 'Invalid mailbox reply. Recheck the driver and platform.' }
        'SMU_NON_OK'         { '固件没有返回成功。请保存返回码与 BIOS 版本，暂停自动应用。'; 'Firmware returned a non-success code. Keep the code and BIOS version. Avoid automation.' }
        'VERIFY_UNAVAILABLE' { '固件已确认接收，复测读数不可用。请查看 PM 表版本和读取错误。'; 'Acknowledged, but telemetry is unavailable. Check PM version and read errors.' }
        'VERIFY_UNSTABLE'    { '固件已确认接收，末次读数达标，但未连续两次达标。请在负载稳定后查看状态。'; 'Acknowledged. The last reading matched, but two in a row are required. Check status at steady load.' }
        'TARGET_MISMATCH'    { '固件已确认接收，末次电压与目标不符。请在空闲时查看实时读数，暂勿安装自启。'; 'Acknowledged. Final voltage disagrees with the target. Check at idle before enabling automation.' }
        'LOG_FAILED'         { '操作已结束，但日志写入失败。请检查保存路径。'; 'Operation completed, but logging failed. Check the output path.' }
        default              { '操作异常，请查看日志。'; 'Operation error. Review the log.' }
    }
    $tip=if ($Lang -eq 'zh') { $tips[0] } else { $tips[1] }
    $detail="$($Result.Target)"
    if ($null -ne $Result.Response) { $detail+=(' RSP=0x{0:X8}' -f $Result.Response) }
    if ($Result.Samples.Count) { $detail+=' V=['+($Result.Samples -join ', ')+']' }
    return "[$($Result.Issue)] $detail · $tip"
}

function Invoke-DrOperation {
    param([ValidateSet('Probe','Status','Low','Full')][string]$Mode,
          [switch]$Automatic, [string]$LogFile = '', [switch]$ManualOverride)
    $result = [pscustomobject]@{
        Target=$Mode; Outcome='Failed'; ExitCode=1; Acknowledged=$false
        Response=$null; Samples=@(); Stage='Lock'; Issue=''
        Probe=$null; Check=$null; Reading=$null; Before=$null; Message=''; Warning=''
    }
    try {
        Invoke-DrLocked {
            try {
                $result.Stage='Check'
                if (-not $Mode) { throw 'An explicit operation mode is required.' }
                if ($Automatic -and $Mode -ne 'Low') { throw 'Automatic mode requires Low.' }
                if ($ManualOverride -and ($Automatic -or $Mode -notin @('Low','Full'))) {
                    throw 'The form factor exception is limited to manual Low and Full.'
                }
                # Evaluate the priority window as soon as this operation owns the lock.
                $defer = $Automatic -and (Test-DrManualPriority)
                $result.Check = Get-DrPreflight -ManualOverride:$ManualOverride
                $p = Assert-DrReady $result.Check
                $result.Probe = $p
                $result.Stage='Read'
                if ($Mode -eq 'Probe') {
                    $result.Outcome = 'Ready'
                    $result.Message = 'CodeName={0} SmuVer=0x{1:X8} MP1_RSP=0x{2:X8} MP1_MSG=0x{3:X8} PMVer=0x{4:X6}' -f $p.CodeName,$p.SmuVer,$p.Mp1Rsp,$p.Mp1Msg,$p.PmVer
                    $result.Message += ' ' + (Format-DrForm $result.Check.Form)
                } elseif ($Mode -eq 'Status') {
                    $result.Reading = Get-DrReading -ExpectedPm $p.PmVer
                    $result.Outcome = if ($result.Reading.Pm) { 'Read' } else { 'Unverified' }
                } elseif ($defer) {
                    $result.Outcome = 'Deferred'
                    $result.Message = 'Skipped during the 20s manual Full priority window.'
                } else {
                    $result.Before = Get-DrReading -ExpectedPm $p.PmVer
                    if ($Automatic -and $result.Before.Mode -eq 'Unknown') {
                        # A firmware change can invalidate a previously supported layout.
                        $result.Outcome = 'Unverified'
                        $result.Reading = $result.Before
                        $result.Message = 'Automatic write skipped.'
                    } elseif ($Automatic -and $result.Before.Mode -eq 'Low') {
                        Start-Sleep -Milliseconds 600
                        $second = Get-DrReading -ExpectedPm $p.PmVer
                        if ($second.Mode -eq 'Unknown') {
                            $result.Outcome = 'Unverified'
                            $result.Reading = $second
                            $result.Message = 'Automatic write skipped.'
                        } elseif ($second.Mode -eq 'Low') {
                            $result.Outcome = 'AlreadyLow'
                            $result.Reading = $second
                        }
                    }
                    if ($result.Outcome -notin @('AlreadyLow','Unverified')) {
                        $opcode = if ($Mode -eq 'Low') { 0x69 } else { 0x68 }
                        $result.Stage='Send'
                        $rsp = [DragonRangePublicSmu]::SendMp1($script:DrBin, $opcode)
                        $result.Response=$rsp
                        if ($rsp -ne 1) { throw ('MP1 0x{0:X2} returned 0x{1:X8}.' -f $opcode,$rsp) }
                        $result.Acknowledged = $true
                        $result.Stage='Verify'
                        $result.Message = 'MP1 0x{0:X2} SMU_OK' -f $opcode
                        if (-not $Automatic -and -not $ManualOverride) {
                            try { Set-DrManualPriority $Mode }
                            catch { $result.Warning = 'Manual priority unavailable. ' + $_.Exception.Message }
                        }
                        $verification = Wait-DrMode -Target $Mode -AfterSend -ExpectedPm $p.PmVer
                        $result.Samples = $verification.Samples
                        $result.Reading = $verification.Reading
                        $result.Outcome = $verification.Outcome
                    }
                }
                $result.ExitCode = switch ($result.Outcome) {
                    'Unverified' { 2 }
                    'Mismatch'   { 3 }
                    'Failed'     { 1 }
                    default      { 0 }
                }
            } catch {
                $result.Message = ($result.Message + ' ' + $_.Exception.GetBaseException().Message).Trim()
                if ($result.Acknowledged) { $result.Outcome = 'Unverified'; $result.ExitCode = 2 }
            }
            if ($result.Reading) { $result.Message = ($result.Message + ' ' + (Format-DrReading $result.Reading)).Trim() }
            if ($result.Samples.Count) { $result.Message += ' SamplesV=[' + ($result.Samples -join ',') + ']' }
            $result.Issue=Get-DrIssueId $result
            if ($result.Issue) { $result.Message="[$($result.Issue)] " + $result.Message }
            if ($LogFile) {
                try { Write-DrLog $LogFile "Mode=$Mode | Result=$($result.Outcome) | $($result.Message) $($result.Warning)" }
                catch {
                    $result.Warning += ' Log write failed. ' + $_.Exception.GetBaseException().Message
                    if ($result.ExitCode -eq 0) { $result.ExitCode=4; $result.Issue='LOG_FAILED' }
                }
            }
        }
    } catch {
        $result.ExitCode=1; $result.Outcome='Failed'
        $result.Issue=Get-DrIssueId $result
        $result.Message="[$($result.Issue)] " + $_.Exception.GetBaseException().Message
        if ($LogFile) {
            try { Write-DrLog $LogFile "Mode=$Mode | Result=Failed | $($result.Message)" }
            catch { $result.Warning='Log write failed. ' + $_.Exception.GetBaseException().Message }
        }
    }
    return $result
}
