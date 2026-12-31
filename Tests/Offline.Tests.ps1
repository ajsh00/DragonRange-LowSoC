# Run in a fresh Windows PowerShell 5.1 STA process. No real module, service,
# scheduled task, elevation, or hardware operation is used by this suite.
param([string]$ScratchRoot=[IO.Path]::GetTempPath())
$ErrorActionPreference='Stop'
if ('DragonRangePublicSmu' -as [type]) { throw 'Run tests in a fresh process.' }
$root = Split-Path -Parent $PSScriptRoot
$core = Join-Path $root 'Core'
$script:Checks=0
function Assert-Check([bool]$Value, [string]$Label) {
    if (-not $Value) { throw "FAIL $Label" }
    $script:Checks++
    Write-Output "PASS $Label"
}
function Assert-Rejected([scriptblock]$Run,[string]$Expected) {
    $message=''
    try { [void](& $Run) } catch { $message=$_.Exception.GetBaseException().Message }
    Assert-Check ($message -like "*$Expected*") "rejected ($Expected) $message"
}
function Read-Code([string]$Leaf) { return [IO.File]::ReadAllText((Join-Path $core $Leaf)) }
$token=[guid]::NewGuid().ToString('N')
$scratch=Join-Path $ScratchRoot ("DrTest_"+$token+'[1]')
[void][IO.Directory]::CreateDirectory($scratch)
$testMutex='Local\DrPci_'+$token
$mock=@'
    public static int SampleIndex = 0;
    public static float[] Samples = null;
    public static long Chip=28;
    public static uint Version=0x00546900;
    public static uint Table=0x540208;
    public static uint[] TableSequence=null;
    public static int TableIndex=0, PmWords=0, Commands=0;
    public static bool ShortTable=false;
    public static uint Rsp=1, Status=1;
    public static float Vsoc=1.1f;
    public static int Writes=0;
    public static bool FailAfterSend=false, FailSend=false;
    public static bool Issued=false, FailRead=false, FailOpen=false;
    public static void Reset(){
        TableSequence=null;TableIndex=PmWords=Commands=0;ShortTable=false;
        SampleIndex=0;Samples=null;Chip=28;Version=0x00546900;Table=0x540208;Rsp=Status=1;
        Vsoc=1.1f;FailAfterSend=FailSend=false;Writes=0;Issued=FailRead=FailOpen=false;
    }
    private static SafeFileHandle OpenAndLoad(string binPath) {
        if (FailOpen) throw new IOException("Simulated module load failure");
        return new SafeFileHandle(IntPtr.Zero,false);
    }
    private static long[] Exec(SafeFileHandle h, string fn, long[] input, int outCount) {
        switch(fn){
            case "ioctl_get_code_name": return new long[]{Chip};
            case "ioctl_get_smu_version": return new long[]{Version};
            case "ioctl_read_smu_register": return new long[]{Issued?Status:Rsp};
            case "ioctl_write_smu_register": if(FailSend) throw new IOException("Mock send error"); ++Writes; if(input[0]==MP1_MSG) {Issued=true; Commands++;} return new long[0];
            case "ioctl_resolve_pm_table":
                if(TableSequence!=null) Table=TableSequence[Math.Min(TableIndex++,TableSequence.Length-1)];
                return new long[]{Table,0L};
            case "ioctl_update_pm_table":return new long[0];
            case "ioctl_read_pm_table":
                if (FailRead || (Issued && FailAfterSend)) throw new IOException("Simulated read failure after acknowledgement");
                if(Samples!=null) Vsoc=Samples[Math.Min(SampleIndex++, Samples.Length-1)];
                PmWords=outCount;
                if(ShortTable) return new long[outCount-1];
                var rr=new long[outCount]; var volts=BitConverter.GetBytes(Vsoc); var amps=BitConverter.GetBytes(3.0f);
                int off=Table==0x540208?0xD4:Table==0x540102?0xB8:0xD0;
                Buffer.BlockCopy(volts,0,rr,off,4);
                Buffer.BlockCopy(amps,0,rr,off+4,4);
                Buffer.BlockCopy(amps,0,rr,off+0x18,4);
                return rr;
            default:throw new Exception("Unknown mock call");
        }
    }
    public static string InspectMutex(string name) {
        string other="none";
        using (var keep=new Mutex(false,name)){
            FailOpen=true;
            try { Probe("dummy"); } catch(IOException) {}
            FailOpen=false;
            var t=new Thread(delegate(){
                try {
                    if(keep.WaitOne(180)){other="acquired"; keep.ReleaseMutex();}
                    else other="timeout";
                } catch(AbandonedMutexException){other="abandoned";keep.ReleaseMutex();}
            });
            t.Start(); t.Join();
            if (other=="timeout") keep.ReleaseMutex();
        }
        return other;
    }
'@
$bridge=(Read-Code 'DragonRangeSmu.cs').Replace('Global\Access_PCI',$testMutex)
$start=$bridge.IndexOf('// Native I/O')
$end=$bridge.IndexOf('// End native I/O')
if($start -lt 0 -or $end -le $start) { throw 'Missing native boundary' }
$bridge=$bridge.Substring(0,$start)+$mock+[Environment]::NewLine+$bridge.Substring($end)
if($bridge -match 'DllImport|DeviceIoControl|CreateFile|GLOBALROOT|Global\\Access_PCI') { throw 'Live I/O detected.' }
Add-Type -TypeDefinition $bridge -Language CSharp
. (Join-Path $core 'SoC.Common.ps1')
$tm=(Read-Code 'TaskManager.ps1').Replace('Global\DragonRange_AutoTask',('Local\DrTask_'+$token))
. ([scriptblock]::Create($tm))
$script:DrInstallDir=Join-Path $scratch 'runtime'
$script:DrMutex='Local\DrMode_'+$token
$script:DrTaskName='DrTest_'+$token
$script:MockKind='Missing'
$script:LegacyAction=$false
$script:IgnoreRegistration=$false
$script:FailAfterCommit=$false
$script:SkipLog=$false
$script:NoChildResult=$false
$script:RejectDriver=$false
$script:RejectRegistration=$false
$script:FakeResult=0
$script:Running=$false
$script:RunCount=0
function Get-DrTask {
    $owned=$script:MockKind -in @('Installed','Disabled')
    $action=if ($owned) { Get-DrTaskArguments }
    if ($script:LegacyAction -and $owned) { $action=$action -replace ' -Automatic$','' }
    return [pscustomobject]@{Kind=$script:MockKind; State='3'; Owned=$owned; Details=''; Arguments=$action}
}
function Reset-DrMockMachine {
    $script:Chassis=@(10)
    $script:MockSystemType=2
    $script:LegacyType=0
    $script:MockVendor='AuthenticAMD'
    $script:MockName='AMD Ryzen 9 7940HX'
    $script:MockPower='Unknown'
    $script:MockAC='Missing'
    $script:MockAdmin=$true
    $script:RejectDriver=$false
    $script:NoEnclosure=$false
    $script:NoSystem=$false
    $script:DriverStarts=0
}
Reset-DrMockMachine
$script:BatteryQueries=0
$script:MockRegistry=$null
function Test-DrAdmin { return $script:MockAdmin }
function Get-DrLineStatus {
    if ($script:MockPower -eq 'Error') {throw 'no power API'}
    return $script:MockPower
}
function Get-ItemProperty {
    param($LiteralPath)
    if ($LiteralPath -like '*CentralProcessor\0') { return $script:MockRegistry }
}
function Get-CimInstance {
    param($ClassName,$Property,$Namespace,$Filter,$ErrorAction)
    switch ($ClassName) {
        'Win32_Processor' {return @{ Manufacturer=$script:MockVendor; Name=$script:MockName }}
        'Win32_SystemEnclosure' {
            if ($script:NoEnclosure) {throw 'SMBIOS query failed'}
            foreach ($type in $script:Chassis) { [pscustomobject]@{ChassisTypes=@($type)} }
        }
        'Win32_ComputerSystem' {
            if ($script:NoSystem) {throw 'System type unavailable'}
            return @{ Model='Computer'; Manufacturer='OEM'; PCSystemTypeEx=$script:MockSystemType; PCSystemType=$script:LegacyType }
        }
        'Win32_PnPEntity' {
            if ($script:MockAC -eq 'Error') { throw 'provider error' }
            if ($script:MockAC -ne 'Missing') {
                return @{ PNPDeviceID='ACPI\ACPI0003\0'; Present=($script:MockAC -ne 'Stale')
                    Status='OK'; ConfigManagerErrorCode=$(if ($script:MockAC -eq 'Disabled') {22} else {0}) }
            }
        }
        'Win32_Battery' { $script:BatteryQueries++; throw 'Battery inventory must not be queried' }
        'BatteryStatus' { $script:BatteryQueries++; throw 'Battery status must not be queried' }
    }
}
function Get-DrDriver {
    param([switch]$Start)
    if ($Start) { $script:DriverStarts++ }
    if ($script:RejectDriver) {throw 'mock signature failure'}
    return 'Running'
}
function Start-Service { throw 'Service operation forbidden' }
function Start-Process { param($FilePath,$Verb,[switch]$Wait,[switch]$PassThru) if($Wait -and $PassThru -and -not $script:NoChildResult){ return @{ExitCode=23} } }
function Start-Sleep { }
function Register-ScheduledTask {
    param($TaskName,$TaskPath,$Xml,[switch]$Force)
    if($TaskName -ne $script:DrTaskName -or $TaskPath -ne '\'){throw 'wrong task'}
    if($script:RejectRegistration){throw 'registration failure'}
    if($script:IgnoreRegistration){return}
    $script:LegacyAction=$false
    $script:MockKind=if (([xml]$Xml).Task.Settings.Enabled -eq 'false') { 'Disabled' } else { 'Installed' }
    if ($script:FailAfterCommit) { throw 'simulated reply lost' }
}
function Unregister-ScheduledTask { $script:MockKind='Missing' }
function Get-ScheduledTaskInfo {
    $script:TestPolls++
    if ($script:TestPolls -eq 2) { return @{LastRunTime=$script:LastRun; LastTaskResult=0x41301} }
    return @{LastRunTime=$script:LastRun; LastTaskResult=$script:FakeResult}
}
function Get-ScheduledTask { return @{State=$(if($script:Running){'Running'}else{'Ready'})} }
function Start-ScheduledTask {
    $script:LastRun=[datetime]::Now
    $script:RunCount++
    if ($script:SkipLog) { return }
    Write-DrLog (Join-Path $script:DrInstallDir 'auto_run.log') 'Mode=Low | Result=AlreadyLow | OK'
}
# All state changes below are in the unique scratch directory or in memory.
try {
    Assert-Check (($env:PSModulePath -split ';')[0] -eq [IO.Path]::Combine($PSHOME,'Modules')) 'native Windows PowerShell modules take precedence'
    foreach ($commandName in 'Get-FileHash','Get-AuthenticodeSignature') {
        Assert-Check ($null -ne (Get-Command -Name $commandName -ErrorAction Stop)) "can resolve $commandName"
    }
    Assert-Check ((Assert-DrModule) -eq [DragonRangePublicSmu]::ModuleSha256) 'bundled hash'
    Assert-Check ((Start-DrHost -File 'ignored.ps1' -Elevate) -eq 23) 'propagate child failure'
    $script:NoChildResult=$true
    $code=Start-DrHost -File 'ignored.ps1' 3>$null
    Assert-Check ($code -eq 1) 'missing child status never becomes success'
    $script:NoChildResult=$false
    $missing=Invoke-DrOperation
    Assert-Check ($missing.Issue -eq 'PREFLIGHT_FAILED' -and [DragonRangePublicSmu]::Writes -eq 0) 'missing mode cannot default to Full'
    # Only the parameter checks execute. Cut the fixture before loading real helpers.
    $worker=Read-Code 'GuiWorker.ps1'
    $cut=$worker.IndexOf('. (Join-Path $PSScriptRoot')
    if($cut -lt 0){ throw 'worker fixture boundary' }
    $entry=[scriptblock]::Create($worker.Substring(0,$cut))
    Assert-Rejected { & $entry } 'job is required'
    foreach ($j in 'Low','Full','Install','Remove','EnableAC','Refresh') {
        Assert-Rejected { & $entry -Job $j -SelfTest } 'SelfTest only'
    }
    Assert-Rejected { & $entry -Job Refresh } 'checked PM'
    Assert-Check ((Get-DrAdapterState $null) -eq 'Unknown' -and (Get-DrPower) -eq 'Unknown') 'missing power data'
    Assert-Check ((Get-DrAdapterState @{Status='Error'}) -eq 'Unknown') 'unknown AC status'
    Assert-Check ((Get-DrAdapterState @{ConfigManagerErrorCode='CM_PROB_DISABLED'}) -eq 'Disabled') 'explicit disabled code'
    Assert-Check ((Get-DrAdapterState @{Status='OK'}) -eq 'OK') 'healthy adapter'
    Assert-Check ([DragonRangePublicSmu]::InspectMutex($testMutex) -eq 'acquired') 'lock released on open failure'
    # No battery provider exists in this fixture. Real chip IDs and responses are mocked.
    foreach ($id in @(8,9,10,14,31,32)) {
        $form=Resolve-DrFormFactor @($id) 0
        Assert-Check ($form.Kind -eq 'Laptop' -and $form.Basis -eq 'Chassis') "laptop chassis $id alone"
    }
    foreach ($id in @(3,4,5,6,7,13,23,30,35,36)) {
        $form=Resolve-DrFormFactor @($id) 2
        Assert-Check ($form.Kind -eq 'NonLaptop') "non-laptop chassis $id wins over mobile system"
    }
    Assert-Check ((Resolve-DrFormFactor @(12,10) 1).Kind -eq 'Laptop') 'dock ignored, notebook chassis has priority'
    Assert-Check ((Resolve-DrFormFactor @(10,3) 2).Kind -eq 'Conflict') 'conflicting host chassis'
    Assert-Check ((Resolve-DrFormFactor @(12) 0).Kind -eq 'Unknown') 'dock alone is inconclusive'
    Assert-Check ((Resolve-DrFormFactor @(2,1) 2).Basis -eq 'SystemType') 'unknown chassis uses mobile system'
    $script:NoEnclosure=$true
    $script:MockSystemType=0
    $script:LegacyType=2
    $fallback=Get-DrPlatform
    Assert-Check ($fallback.Form.Kind -eq 'Laptop' -and $fallback.Form.Basis -eq 'SystemType') 'system type fallback (legacy, enclosure error)'
    $script:MockSystemType=1
    Assert-Check ((Get-DrPlatform).Form.Kind -eq 'NonLaptop') 'extended type wins over legacy type'
    $script:NoSystem=$true
    Assert-Check ((Get-DrPlatform).Form.Kind -eq 'Unknown') 'no form information is not a laptop'
    $script:NoEnclosure=$false
    Assert-Check ((Get-DrPlatform).Form.Kind -eq 'Laptop') 'notebook survives system WMI failure'
    Reset-DrMockMachine
    $script:MockVendor=''
    $script:MockRegistry=@{VendorIdentifier='AuthenticAMD'}
    Assert-Check ((Get-DrPlatform).Amd) 'vendor fallback without model whitelist'
    $script:MockRegistry=$null
    Assert-Check ((Get-DrBlockReason (Get-DrPreflight)) -match 'vendor unavailable') 'missing vendor report'
    Reset-DrMockMachine
    $script:MockPower='Online'
    Assert-Check ((Get-DrPower) -eq 'AC') 'AC status without battery'
    $script:MockPower='Offline'
    Assert-Check ((Get-DrPower) -eq 'DC') 'offline is distinct from unknown'
    $script:MockPower='Error'
    Assert-Check ((Get-DrPower) -eq 'Unknown') 'failed power API is unknown'
    $script:MockAC='Error'
    Assert-Check ((Get-DrAdapterState (Get-DrAcDevice)) -eq 'Unknown') 'PnP query failure is advisory'
    $script:MockAC='Stale'
    Assert-Check (-not (Get-DrAcDevice)) 'ignore stale adapter'
    $script:MockAC='Disabled'
    Assert-Check ((Get-DrAdapterState (Get-DrAcDevice)) -eq 'Disabled') 'explicitly disabled adapter'
    $script:MockName='Engineering sample'
    [DragonRangePublicSmu]::Reset()
    $dry=Get-DrPreflight -SelfTest
    Assert-Check (-not $dry.Probe -and $script:DriverStarts -eq 0) 'UI self-test cannot start driver or open hardware'
    $probe=Invoke-DrOperation Probe
    Assert-Check ($probe.Outcome -eq 'Ready' -and $probe.Message -match 'Form=Laptop' -and $probe.Probe.CodeName -eq 28) 'chip identity wins over CPU marketing name'
    $status=Invoke-DrOperation Status
    Assert-Check ($status.Outcome -eq 'Read' -and [DragonRangePublicSmu]::Writes -eq 0) 'no-battery status with missing power data'
    foreach ($target in 'Low','Full','Automatic') {
        [DragonRangePublicSmu]::Reset()
        $mode=if ($target -eq 'Full') { 'Full' } else { 'Low' }
        if ($mode -eq 'Full') { [DragonRangePublicSmu]::Samples=@(0.81,1.10,1.10) }
        else { [DragonRangePublicSmu]::Samples=@(1.10,0.81,0.81) }
        $op=Invoke-DrOperation $mode -Automatic:($target -eq 'Automatic')
        Assert-Check ($op.Outcome -eq 'Confirmed' -and $op.Acknowledged -and $op.ExitCode -eq 0) "no battery, no AC information, $target"
    }
    [DragonRangePublicSmu]::Reset()
    $script:Chassis=@(3)
    $script:MockName='AMD Ryzen 9 7945HX'
    $script:DriverStarts=0
    foreach ($target in 'Low','Full','Automatic','Probe','Status') {
        $mode=if ($target -eq 'Automatic') { 'Low' } else { $target }
        $op=Invoke-DrOperation $mode -Automatic:($target -eq 'Automatic')
        Assert-Check ($op.ExitCode -eq 1 -and $op.Message -match 'Form=NonLaptop' -and -not $op.Probe) "desktop HX blocks $target"
    }
    Assert-Rejected { Install-DrTask -ConfirmManualTest } 'NonLaptop'
    $script:Chassis=@(2)
    $script:MockSystemType=0
    Assert-Check ((Invoke-DrOperation Low).Message -match 'Form=Unknown') 'unknown form blocks switching'
    $script:Chassis=@(10,3)
    Assert-Check ((Invoke-DrOperation Full).Message -match 'Form=Conflict') 'conflict blocks switching'
    $script:Chassis=@(10)
    $script:MockAdmin=$false
    Assert-Check ((Invoke-DrOperation Low).Message -match 'Administrator') 'no elevation'
    $script:MockAdmin=$true
    $script:MockVendor='GenuineIntel'
    Assert-Check ((Invoke-DrOperation Low).Message -match 'AMD Dragon Range') 'wrong vendor despite HX name'
    Assert-Check ($script:DriverStarts -eq 0 -and [DragonRangePublicSmu]::Writes -eq 0) 'blocked platforms cannot request driver start or write'
    Reset-DrMockMachine
    $script:MockName='AMD Ryzen 9 9955HX'
    [DragonRangePublicSmu]::Chip=999
    Assert-Check ((Invoke-DrOperation Low).Message -match 'Unsupported CPU' -and [DragonRangePublicSmu]::Writes -eq 0) 'HX suffix on different silicon'
    [DragonRangePublicSmu]::Reset()
    $script:Chassis=@()
    $fallback=Invoke-DrOperation Probe
    Assert-Check ($fallback.ExitCode -eq 0 -and $fallback.Check.Form.Basis -eq 'SystemType') 'empty chassis with mobile system'
    Reset-DrMockMachine
    foreach($version in 0x540208,0x540108,0x540005) {
        [DragonRangePublicSmu]::Table=$version
        $rr=Get-DrReading
        Assert-Check ($rr.Mode -eq 'Full' -and [math]::Abs($rr.Pm.SocV-1.1) -lt 0.001) ('layout 0x{0:X6}' -f $version)
    }
    Assert-Check ([DragonRangePublicSmu]::PmWords -eq 30 -and $rr.Pm.MiscI -eq 3) 'bounded PM read includes last MISC field'
    [DragonRangePublicSmu]::ShortTable=$true
    Assert-Check ((Get-DrReading).Error -like '*Incomplete PM*') 'refuse truncated PM data'
    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::Chip=16
    Assert-Check ((Get-DrReading).Mode -eq 'Unknown' -and [DragonRangePublicSmu]::PmWords -eq 0) 'refresh rejects non-Dragon Range without reading PM'
    [DragonRangePublicSmu]::Reset()
    $pm=(Get-DrReading).Pm
    foreach ($invalid in 'SocI','CoreI','MiscI','CoreV','MiscV') {
        $previous=$pm.$invalid
        $pm.$invalid=-1
        Assert-Check ((Get-DrMode $pm) -eq 'Unknown') "invalid negative $invalid"
        $pm.$invalid=$previous
    }
    [DragonRangePublicSmu]::Table=0x540102
    Assert-Check ((Get-DrReading).Mode -eq 'Unknown') 'unsupported layout'
    [DragonRangePublicSmu]::Reset()
    foreach($v in @(0,-0.3,[float]::NaN,[float]::PositiveInfinity,8.0)){
        [DragonRangePublicSmu]::Vsoc=$v
        Assert-Check ((Get-DrReading).Mode -eq 'Unknown') "invalid voltage $v"
    }
    foreach($case in 'WrongCPU','WrongSMU','WrongPrefix','Zero','AllOnes','BadSignature') {
        [DragonRangePublicSmu]::Reset()
        $script:RejectDriver=$case -eq 'BadSignature'
        switch($case){
            WrongCPU { [DragonRangePublicSmu]::Chip=16 }
            WrongSMU { [DragonRangePublicSmu]::Version=0x00556900 }
            WrongPrefix { [DragonRangePublicSmu]::Version=0x01546900 }
            Zero { [DragonRangePublicSmu]::Rsp=0 }
            AllOnes { [DragonRangePublicSmu]::Rsp=[uint32]::MaxValue }
        }
        $r=Invoke-DrOperation Low
        Assert-Check ($r.ExitCode -eq 1 -and [DragonRangePublicSmu]::Writes -eq 0) "preflight $case ($($r.Message))"
    }
    $script:RejectDriver=$false
    [DragonRangePublicSmu]::Reset()
    Assert-Rejected { [DragonRangePublicSmu]::SendMp1('dummy',0) } 'Blocked'
    [DragonRangePublicSmu]::Rsp=[uint32]::MaxValue
    Assert-Rejected { [DragonRangePublicSmu]::SendMp1('dummy',0x69) } 'not ready'
    Assert-Rejected { Install-DrTask -ConfirmManualTest } 'mailbox unavailable'
    [DragonRangePublicSmu]::Reset()
    $status=Invoke-DrOperation Status -LogFile (Join-Path $scratch 'test.log')
    Assert-Check ($status.ExitCode -eq 0 -and [IO.File]::ReadAllText((Join-Path $scratch 'test.log')) -match 'Mode=Status') 'status log in bracket path'
    $log=Join-Path $scratch 'trim.log'
    1..65 | ForEach-Object { Write-DrLog $log "Mode=Status | line-$_" }
    $lines=[IO.File]::ReadAllLines($log)
    Assert-Check ($lines.Count -eq 60 -and $lines[0].EndsWith('line-6') -and $lines[59].EndsWith('line-65')) 'log rotation'
    $legacyLog=Join-Path $scratch 'old.log'
    [IO.File]::WriteAllText($legacyLog,'2026-01-01 09:03:00 | Mode=Low  | MP1 0x69 -> SMU_OK | PMVer=0x000000')
    Write-DrLog $legacyLog 'Mode=Status | OK'
    Assert-Check ([IO.File]::ReadAllLines($legacyLog).Count -eq 2) 'v1.0.0 log can continue without data loss'
    $foreign=Join-Path $scratch 'other.txt'
    [IO.File]::WriteAllLines($foreign,[string[]](1..70))
    $original=(Get-FileHash -LiteralPath $foreign).Hash
    $conflict=Invoke-DrOperation Status -LogFile $foreign
    Assert-Check ($conflict.ExitCode -eq 4 -and (Get-FileHash -LiteralPath $foreign).Hash -eq $original) 'never rotate unrelated documents'
    Assert-Rejected { Write-DrLog (Join-Path $scratch 'target.ps1') 'Mode=Low | test' } 'separate output'
    $openLog=[IO.File]::Open($legacyLog,'Open','Read','Read')
    $blockedReplace=$false
    try { Write-DrLog $legacyLog 'Mode=Status | new' }
    catch { $blockedReplace=$_.Exception.GetBaseException() -is [IO.IOException] }
    finally { $openLog.Dispose() }
    Assert-Check $blockedReplace 'report a locked destination'
    Assert-Check ([IO.File]::ReadAllLines($legacyLog).Count -eq 2) 'failed replacement retains last complete log'
    $badLock=Join-Path $scratch 'locked.log'
    $validMutex=$script:DrMutex
    try {
        $script:DrMutex='Local\DrLocked_'+$token
        $otherKind=[Threading.EventWaitHandle]::new($false,'AutoReset',$script:DrMutex)
        $lockFailure=Invoke-DrOperation Low -LogFile $badLock
        Assert-Check ($lockFailure.Issue -eq 'LOCK_FAILED' -and [IO.File]::ReadAllText($badLock) -match 'LOCK_FAILED' -and [DragonRangePublicSmu]::Writes -eq 0) 'unavailable operation lock has a log and no write'
    } finally { $script:DrMutex=$validMutex; if($otherKind){$otherKind.Dispose()} }
    $r=Invoke-DrOperation Status -LogFile (Join-Path $scratch 'absent\bad.log')
    Assert-Check ($r.ExitCode -eq 4 -and $r.Warning) 'log errors reported'
    Assert-Check ($r.Issue -eq 'LOG_FAILED') 'log failure has a distinct error ID'
    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::Status=0
    $timeout=Invoke-DrOperation Low
    Assert-Check ($timeout.Issue -eq 'SMU_TIMEOUT' -and $timeout.Response -eq 0 -and -not $timeout.Acknowledged) 'no reply is not a rejection'
    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::Status=[uint32]::MaxValue
    $invalidReply=Invoke-DrOperation Low
    Assert-Check ($invalidReply.Issue -eq 'INVALID_REPLY' -and (Format-DrIssue $invalidReply) -match '0xFFFFFFFF') 'invalid post-send mailbox value'
    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::FailSend=$true
    $sendErr=Invoke-DrOperation Low
    Assert-Check ($sendErr.Issue -eq 'SEND_ERROR' -and $null -eq $sendErr.Response -and -not $sendErr.Acknowledged) 'transport failure before receipt'
    [DragonRangePublicSmu]::Reset()
    $mismatch=Invoke-DrOperation Low
    Assert-Check ($mismatch.ExitCode -eq 3 -and $mismatch.Acknowledged -and $mismatch.Outcome -eq 'Mismatch') 'Low with unchanged voltage'
    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::Vsoc=0.816
    $fullMismatch=Invoke-DrOperation Full
    Assert-Check ($fullMismatch.ExitCode -eq 3) 'Full still low'
    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::Status=2
    $rejected=Invoke-DrOperation Low
    Assert-Check ($rejected.ExitCode -eq 1 -and -not $rejected.Acknowledged) 'rejected send'
    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::FailAfterSend=$true
    $readFail=Invoke-DrOperation Low
    Assert-Check ($readFail.ExitCode -eq 2 -and $readFail.Acknowledged -and -not $readFail.Reading.Pm) 'acknowledged but read failed'
    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::Table=0x540999
    $unknown=Invoke-DrOperation Low
    Assert-Check ($unknown.ExitCode -eq 2 -and -not $unknown.Reading.Pm) 'acknowledged with unsupported PM'
    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::Samples=@(1.1,0.82,1.1,1.1,0.81)
    $unstable=Invoke-DrOperation Low
    Assert-Check ($unstable.ExitCode -eq 2) 'single matching final sample is insufficient'
    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::Samples=@(1.1,0.82,1.1,0.81,0.82)
    $low=Invoke-DrOperation Low
    Assert-Check ($low.ExitCode -eq 0 -and $low.Outcome -eq 'Confirmed' -and [DragonRangePublicSmu]::SampleIndex -eq 5) 'only consecutive matches count'
    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::Vsoc=0.82
    $skip=Invoke-DrOperation Low -Automatic
    Assert-Check ($skip.Outcome -eq 'AlreadyLow' -and [DragonRangePublicSmu]::Writes -eq 0) 'automatic duplicate skipped'

    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::Table=0x540999
    $skip=Invoke-DrOperation Low -Automatic
    Assert-Check ($skip.Outcome -eq 'Unverified' -and $skip.ExitCode -eq 2 -and [DragonRangePublicSmu]::Writes -eq 0) 'automatic write blocked after unsupported firmware change'
    [DragonRangePublicSmu]::Reset()
    Assert-Check ($skip.Issue -eq 'READ_FAILED' -and -not $skip.Acknowledged) 'telemetry skip distinguished from post-send failure'
    Assert-Check ($rejected.Issue -eq 'SMU_NON_OK' -and $rejected.Response -eq 2 -and (Format-DrIssue $rejected 'zh') -match '0x00000002') 'non-success reply retained verbatim'
    Assert-Check ($readFail.Issue -eq 'VERIFY_UNAVAILABLE' -and $unknown.Issue -eq 'VERIFY_UNAVAILABLE' -and $readFail.Acknowledged) 'ACK survives failed telemetry'
    Assert-Check ($mismatch.Issue -eq 'TARGET_MISMATCH' -and $mismatch.Samples.Count -eq 4 -and (Format-DrIssue $mismatch 'en') -match '1.100') 'mismatch includes all post-send samples'
    Assert-Check ($unstable.Issue -eq 'VERIFY_UNSTABLE' -and $unstable.Response -eq 1 -and $unstable.Samples[-1] -eq '0.810') 'insufficient confirmation distinguished from mismatch'
    Assert-Check (-not $low.Issue -and $low.Samples.Count -eq 4 -and $low.Samples[0] -eq '0.820') 'success retains samples without error ID'
    foreach ($r in @($mismatch,$unstable,$timeout,$invalidReply,$sendErr,$readFail,$rejected,$skip)) {
        $en=Format-DrIssue $r 'en'
        $zh=Format-DrIssue $r 'zh'
        Assert-Check ($en.Contains($r.Issue) -and $zh.Contains($r.Issue) -and $en -ne $zh -and $en.Length -gt 30) "bilingual tip $($r.Issue)"
    }
    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::Samples=@(1.10,0.81,[float]::NaN,0.81,0.82)
    $retry=Invoke-DrOperation Low
    Assert-Check ($retry.Outcome -eq 'Confirmed' -and ($retry.Samples -join ',') -eq '0.810,?,0.810,0.820' -and [DragonRangePublicSmu]::Commands -eq 1) 'interrupted samples restart confirmation without resending'
    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::Samples=@(1.10,0.81,0.81)
    [DragonRangePublicSmu]::TableSequence=@(0x540208,0x540208,0x540208,0x540108)
    $mixed=Invoke-DrOperation Low
    Assert-Check ($mixed.Issue -eq 'VERIFY_UNAVAILABLE' -and $mixed.Acknowledged -and $mixed.Reading.LayoutFault -and $mixed.Message -like '*version changed*') 'two different layouts never confirm success'
    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::Vsoc=0.81
    [DragonRangePublicSmu]::TableSequence=@(0x540208,0x540208,0x540005)
    $mixed=Invoke-DrOperation Low -Automatic
    Assert-Check ($mixed.Issue -eq 'READ_FAILED' -and [DragonRangePublicSmu]::Writes -eq 0) 'layout change blocks automatic duplicate check'
    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::TableSequence=@(0,0x540208)
    $mixed=Invoke-DrOperation Low -Automatic
    Assert-Check ($mixed.Issue -eq 'READ_FAILED' -and [DragonRangePublicSmu]::Writes -eq 0) 'failed PM probe cannot authorize automation'
    [DragonRangePublicSmu]::Reset()
    $properties=@{Author='DragonRangeLowSoC'; Account='SYSTEM';Count=1;Enabled=$true;Execute=$script:DrExe;Arguments=Get-DrTaskArguments}
    Assert-Check ((Get-DrTaskKind $properties) -eq 'Installed') 'public task identity'
    $properties.Arguments=$properties.Arguments -replace ' -Automatic$',''
    Assert-Check ((Get-DrTaskKind $properties) -eq 'Installed') 'public v1.0.0 action still updatable'
    $properties.Enabled=$false
    Assert-Check ((Get-DrTaskKind $properties) -eq 'Disabled') 'disabled task state'
    $properties.Arguments='wrong action'
    Assert-Check ((Get-DrTaskKind $properties) -eq 'Unrecognized') 'unrecognized task refused'
    foreach($kind in 'Unrecognized','Unknown'){
        $script:MockKind=$kind
        Assert-Rejected { Install-DrTask -ConfirmManualTest } 'ownership'
        Assert-Rejected { Uninstall-DrTask } 'ownership'
    }
    $script:MockKind='Missing'
    [void][IO.Directory]::CreateDirectory($script:DrInstallDir)
    $emptyRemoval=Uninstall-DrTask
    Assert-Check ($emptyRemoval.Success -and [IO.Directory]::Exists($script:DrInstallDir)) 'unowned empty directory retained'
    $receiptFile=Join-Path $script:DrInstallDir '.dragonrange'
    [IO.File]::WriteAllText($receiptFile,'invalid')
    $script:MockKind='Installed'
    Assert-Rejected { Uninstall-DrTask } 'Invalid installation receipt'
    Assert-Check ($script:MockKind -eq 'Installed' -and [IO.File]::ReadAllText($receiptFile) -eq 'invalid') 'corrupted receipt not overwritten'
    [IO.File]::Delete($receiptFile)
    $legacyExtra=Join-Path $script:DrInstallDir 'DragonRangeSmu.cs'
    $legacyFile=Join-Path $script:DrInstallDir 'Set-SoCMode.ps1'
    [IO.File]::WriteAllText($legacyFile,'previous runtime')
    [IO.File]::WriteAllText($legacyExtra,'keep')
    $script:LegacyAction=$true
    [DragonRangePublicSmu]::Vsoc=0.81
    Assert-Rejected {Install-DrTask -ConfirmManualTest} 'outside the previous installation'
    $legacyRemoval=Uninstall-DrTask
    Assert-Check ($legacyRemoval.Success -and -not [IO.File]::Exists($legacyFile) -and [IO.File]::ReadAllText($legacyExtra) -eq 'keep') 'legacy cleanup removes only the old runtime'
    $script:LegacyAction=$false
    [IO.File]::Delete($legacyExtra)
    [IO.Directory]::Delete($script:DrInstallDir,$false)
    Assert-Rejected { Install-DrTask } 'manual Low'
    [DragonRangePublicSmu]::Vsoc=1.1
    Assert-Rejected { Install-DrTask -ConfirmManualTest } 'Fresh Low'
    [DragonRangePublicSmu]::Vsoc=0.81
    [xml]$xml=New-DrTaskXml
    Assert-Check ($xml.Task.Settings.MultipleInstancesPolicy -eq 'IgnoreNew' -and $xml.Task.Triggers.ChildNodes.Count -eq 4 -and
        $xml.Task.Actions.Exec.Arguments -eq (Get-DrTaskArguments) -and $xml.Task.Actions.Exec.Command -eq $script:DrExe) 'task XML and arguments'
    [DragonRangePublicSmu]::TableSequence=@(0x540208,0x540208,0x540005)
    Assert-Rejected {Install-DrTask -ConfirmManualTest} 'version changed'
    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::Vsoc=0.81
    $script:IgnoreRegistration=$true
    Assert-Rejected { Install-DrTask -ConfirmManualTest } 'Registration verification failed'
    Assert-Check (-not [IO.Directory]::Exists($script:DrInstallDir)) 'post-registration missing task rolls back files'
    $script:IgnoreRegistration=$false
    $script:RejectRegistration=$true
    Assert-Rejected { Install-DrTask -ConfirmManualTest } 'registration failure'
    Assert-Check (-not [IO.Directory]::Exists($script:DrInstallDir)) 'deployment rolled back'
    $script:RejectRegistration=$false
    $script:FailAfterCommit=$true
    Assert-Rejected {Install-DrTask -ConfirmManualTest} 'Runtime retained'
    Assert-Check ((Test-DrReceipt) -and $script:MockKind -eq 'Installed' -and [IO.File]::Exists($legacyFile)) 'preserve files if task registered before error'
    $script:FailAfterCommit=$false
    [void](Uninstall-DrTask)
    $script:MockKind='Installed'
    Install-DrTask -ConfirmManualTest
    Assert-Check ((Test-DrReceipt) -and [IO.File]::Exists($legacyFile)) 'repair missing runtime directory'
    [void](Uninstall-DrTask)
    $script:LegacyAction=$true
    $script:MockKind='Installed'
    [void][IO.Directory]::CreateDirectory($script:DrInstallDir)
    [IO.File]::WriteAllText($legacyFile,'old')
    $script:RejectRegistration=$true
    Assert-Rejected { Install-DrTask -ConfirmManualTest } 'registration failure'
    Assert-Check ([IO.File]::ReadAllText($legacyFile) -eq 'old' -and -not (Test-DrReceipt)) 'failed upgrade restores legacy script'
    $script:RejectRegistration=$false
    Install-DrTask -ConfirmManualTest
    Assert-Check (-not $script:LegacyAction -and (Get-DrReceiptKind) -eq 'Current') 'upgrade from v1.0.0'
    Assert-Check ((Test-DrReceipt) -and $script:MockKind -eq 'Installed' -and [IO.File]::Exists((Join-Path $script:DrInstallDir 'DragonRangeSmu.cs'))) 'runtime installed'
    $script:MockKind='Disabled'
    Install-DrTask -ConfirmManualTest
    Assert-Check ($script:MockKind -eq 'Disabled' -and (Test-DrReceipt)) 'update preserves disabled state'
    Assert-Rejected { Install-DrTask -ConfirmManualTest -RunNow } 'disabled task'
    Assert-Check ($script:RunCount -eq 0) 'disabled task is never started'
    $script:MockKind='Installed'
    $script:LastRun=[datetime]::MinValue
    $script:TestPolls=0
    $script:FakeResult=1
    Assert-Rejected { Start-DrTaskTest } 'returned 1'
    $script:LastRun=[datetime]::MinValue
    Assert-Check ($script:TestPolls -ge 3) 'running code cannot report success'
    $script:FakeResult=0
    Start-DrTaskTest
    Assert-Check ($script:RunCount -eq 2) 'fresh task result and log'
    $script:LastRun=[datetime]::MinValue
    $script:SkipLog=$true
    [IO.File]::SetLastWriteTimeUtc((Join-Path $script:DrInstallDir 'auto_run.log'),[datetime]::UtcNow.AddMinutes(1))
    Assert-Rejected { Start-DrTaskTest } 'No fresh auto-task log'
    $script:SkipLog=$false
    [DragonRangePublicSmu]::Reset()
    $trialFull=Invoke-DrOperation Full -ManualOverride
    Assert-Check ($trialFull.Acknowledged -and -not (Test-DrManualPriority)) 'manual exception creates no automatic marker'
    [DragonRangePublicSmu]::Reset()
    $goodFull=Invoke-DrOperation Full
    $fullWrites=[DragonRangePublicSmu]::Writes
    $priority=Invoke-DrOperation Low -Automatic
    Assert-Check ($goodFull.Outcome -eq 'Confirmed' -and $priority.Outcome -eq 'Deferred' -and [DragonRangePublicSmu]::Writes -eq $fullWrites) 'manual Full priority'
    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::Vsoc=0.81
    $trialLow=Invoke-DrOperation Low -ManualOverride
    Assert-Check ($trialLow.Acknowledged -and (Test-DrManualPriority)) 'manual exception leaves existing priority intact'
    $fullWrites=[DragonRangePublicSmu]::Writes
    $script:RejectDriver=$true
    $other=Join-Path $script:DrInstallDir 'unrelated.txt'
    [IO.File]::WriteAllText($other,'keep')
    $removal=Uninstall-DrTask -RestoreFullAC
    Assert-Check (-not $removal.Success -and $removal.Task -eq 'Removed' -and $removal.Restore -like 'Failed*' -and [IO.File]::Exists($other)) 'independent restore failure; unrelated file preserved'
    Assert-Check ([DragonRangePublicSmu]::Writes -eq $fullWrites) 'restore respects failed driver check'
    $script:RejectDriver=$false
    [IO.File]::Delete($other)
    [DragonRangePublicSmu]::Reset()
    [DragonRangePublicSmu]::Vsoc=0.81
    Install-DrTask -ConfirmManualTest
    $handle=[IO.File]::Open((Join-Path $script:DrInstallDir 'RyzenSMU.bin'),'Open','Read','None')
    try { $partial=Uninstall-DrTask } finally { $handle.Dispose() }
    Assert-Check (-not $partial.Success -and $partial.Cleanup -like 'Failed*' -and (Test-DrReceipt)) 'cleanup errors reported and retryable'
    $again=Uninstall-DrTask
    Assert-Check ($again.Success -and $again.Restore -eq 'Skipped' -and -not [IO.Directory]::Exists($script:DrInstallDir)) 'remove-only retry'
    # Load the real WPF layout and view functions, excluding entry points, events and jobs.
    $gui=Read-Code 'DragonRange-GUI.ps1'
    $a=$gui.IndexOf('Add-Type -AssemblyName PresentationFramework')
    $b=$gui.IndexOf('function Start-DrWork')
    if ($a -lt 0 -or $b -lt $a) { throw 'GUI fixture boundary mismatch' }
    $view=$gui.Substring($a,$b-$a).Replace('$PSScriptRoot','$core')
    if($view -match 'ShowDialog|BeginInvoke|RunAs|Invoke-DrOperation'){ throw 'Unexpected GUI side effect' }
    $view += $gui.Substring($gui.IndexOf('function Get-DrReport'), $gui.IndexOf('# Bind controls only after') - $gui.IndexOf('function Get-DrReport'))
    . ([scriptblock]::Create($view))
    Apply-StaticLabels
    $selfLog=Join-Path $scratch 'selftest.txt'
    Write-DrSelfTestReport $selfLog @('=== GUI SELF-TEST REPORT ===','first')
    Write-DrSelfTestReport $selfLog @('=== GUI SELF-TEST REPORT ===','second')
    Assert-Check (([IO.File]::ReadAllLines($selfLog))[1] -eq 'second') 'self-test can reuse the same file'
    Assert-Rejected { Write-DrSelfTestReport $foreign @('=== GUI SELF-TEST REPORT ===','test') } 'not a self-test report'
    $c=@{ Admin=$true; Form=(Resolve-DrFormFactor @(10) 2); Amd=$true; Vendor='AuthenticAMD'; Cpu='Test Ryzen'; Adapter='OK'; Hash=[DragonRangePublicSmu]::ModuleSha256
        Probe=[DrProbeResult]@{ CodeName=28; SmuVer=0x00546900; Mp1Rsp=1; PmVer=0x540208 }; Services=@() }
    $script:Task=@{Kind='Disabled';Owned=$true}
    $script:MockKind='Disabled'
    Show-DrChecks $c
    Update-ActionButtonStates
    Assert-Check ($script:IsEligible -and -not $ctrl.BtnInstallTask.IsEnabled -and $ctrl.BtnUninstall.IsEnabled) 'existing task does not bypass manual check'
    $c.Probe.Mp1Rsp=[uint32]::MaxValue
    Show-DrChecks $c
    Assert-Check (-not $script:IsEligible -and $script:CheckResults['MP1'] -like 'FAIL*') 'GUI blocks unsigned all-ones'
    $c.Probe.Mp1Rsp=1
    $c.Adapter='Unknown'
    Show-DrChecks $c
    Assert-Check ($script:IsEligible -and $script:CheckResults['FormFactor'] -like 'PASS*') 'unknown adapter does not affect laptop check'
    $c.Adapter='Disabled'
    Show-DrChecks $c
    Assert-Check ($script:IsEligible -and $script:CheckResults['Advisory'] -like 'WARN*' -and $ctrl.TxtBanner.Text -ne (T 'BannerReady')) 'optional AC repair remains advisory'
    $c.Form=Resolve-DrFormFactor @(3) 2
    Show-DrChecks $c
    Update-ActionButtonStates
    Assert-Check (-not $script:IsEligible -and -not $ctrl.BtnLow.IsEnabled -and -not $ctrl.BtnFull.IsEnabled -and $ctrl.BtnUninstall.IsEnabled) 'desktop blocks switching but permits task removal'
    $c.Form=Resolve-DrFormFactor @(2) 2
    $script:Preflight=$c
    Show-DrChecks $c
    Assert-Check ($script:IsEligible -and (Get-DrReport) -match 'Basis=SystemType') 'GUI report includes fallback evidence'
    Assert-Check ($ctrl.BtnCopyCompat -and (Get-DrCompatibilityReport) -match 'Low \| NotTested' -and (Get-DrCompatibilityReport) -match 'Full \| NotTested') 'initial mailbox status never counts as command acceptance'
    foreach($op in @($low,$mismatch,$fullMismatch,$readFail,$unknown,$rejected)){
        Complete-DrWork @{ Job=$op.Target; Operation=$op; Reading=$op.Reading; Task=Get-DrTask; Power='Unknown' }
        $expected=$op -eq $low
        Assert-Check (($ctrl.BtnInstallTask.IsEnabled -eq $expected) -and ($script:ManualLowVerified -eq $expected)) "GUI verification $($op.Target) $($op.Outcome)"
    }
    Assert-Check ($ctrl.TxtBanner.Text -ne (T 'BannerReady')) 'command failure replaces the ready banner'
    Assert-Check ($ctrl.TxtActionHint.Text -match 'SMU_NON_OK' -and $ctrl.TxtActionHint.Text -match '0x00000002') 'direct hint on failure after successful checks'
    Assert-Check ((Get-DrCompatibilityReport) -match 'Full \| NotTested') 'changed PM table clears earlier Full record'
    Save-DrManualResult @{Operation=$fullMismatch;PowerBefore='AC';Power='AC'}
    Assert-Check ((Get-DrCompatibilityReport) -match 'Low \| Ack=NonOK Reply=0x00000002' -and (Get-DrCompatibilityReport) -match 'Full \| Ack=Yes .*Issue=TARGET_MISMATCH') 'reports preserve separate Low and Full outcomes'
    Assert-Check ($ctrl.ValSocW.Text -eq '-- W' -and (Get-DrReport) -match 'Telemetry unavailable') 'stale GUI values and diagnostics cleared'
    $script:Task=@{Kind='Unknown';Owned=$false}
    Update-ActionButtonStates
    Assert-Check (-not $ctrl.BtnUninstall.IsEnabled -and -not $ctrl.BtnInstallTask.IsEnabled) 'no task changes on access error'
    $script:Lang='en'
    Apply-StaticLabels
    Update-TelemetryUI $low.Reading
    Assert-Check ($ctrl.ValMode.Text -eq 'Low SoC' -and $ctrl.ValPowerSrc.Text -eq 'Power unknown') 'compact label and unknown power'
    Add-Log 'PrivateLogMarker'
    Assert-Check ((Get-DrCompatibilityReport) -notmatch 'PrivateLogMarker|Activity|Access is denied') 'short report excludes log and task details'
    foreach ($special in @($timeout,$invalidReply,$sendErr)){
        Save-DrManualResult @{Operation=$special;PowerBefore='AC';Power='AC'}
        Assert-Check ((Get-DrCompatibilityReport) -match 'Low \| Ack=Unknown') "indeterminate ACK $($special.Issue)"
    }
    Save-DrManualResult @{Operation=$readFail;PowerBefore='AC';Power='AC'}
    Assert-Check ((Get-DrCompatibilityReport) -match 'Low \| Ack=Yes .*Result=Unverified .*Estimated=\?') 'no voltage claim from acknowledgement alone'
    Save-DrManualResult @{Operation=$low;PowerBefore='AC';Power='AC'}
    $report=Get-DrCompatibilityReport
    Assert-Check ($report -match 'Estimated=Full->Low Power=AC->AC' -and $report -match 'BeforeV=1.100 SamplesV=0.820,1.100,0.810,0.820') 'actual estimated transition with invariant decimals'
    Save-DrManualResult @{Operation=$goodFull;PowerBefore='AC';Power='DC'}
    Assert-Check ((Get-DrCompatibilityReport) -match 'Estimated=Full->Full Power=AC->DC') 'already in target is not a transition'
    $script:Preflight.Bios='mock-upgrade'
    Assert-Check ((Get-DrCompatibilityReport) -notmatch 'Ack=') 'firmware change cannot inherit reports'
    Complete-DrWork @{Job='Check';Check=$script:Preflight;Task=Get-DrTask;Power='AC'}
    Assert-Check ($ctrl.CheckDetails.Visibility -eq 'Visible') 'adapter warning opens optional repair'
    $script:Preflight.Adapter='OK'
    Complete-DrWork @{Job='Check';Check=$script:Preflight;Task=Get-DrTask;Power='AC'}
    Assert-Check ($ctrl.CheckDetails.Visibility -eq 'Collapsed' -and -not $script:LastSwitch) 'clear previous switch and collapse successful preflight'
    Assert-Check ($script:ManualResults.Count -eq 0 -and (Get-DrCompatibilityReport) -match 'Low \| NotTested') 'explicit recheck clears session results'
    Complete-DrWork @{Job='Low';Operation=$lockFailure;Task=Get-DrTask;Power='AC'}
    Assert-Check ($ctrl.TxtBanner.Text -ne (T 'BannerReady') -and $ctrl.TxtActionHint.Text -match 'LOCK_FAILED') 'lock failure replaces ready status'
    Complete-DrWork @{Job='Low';Operation=$low;Reading=$low.Reading;Task=Get-DrTask;Power='AC';Warning='receipt unavailable'}
    Assert-Check ($script:ManualLowVerified -and $ctrl.TxtLog.Text -like '*receipt unavailable*') 'task warning does not hide the completed switch'
    $script:Pending=@{Name='Full'}
    Update-ActionButtonStates
    Assert-Check (-not $ctrl.BtnFull.IsEnabled -and -not $ctrl.BtnRecheck.IsEnabled -and -not $ctrl.BtnCopyCompat.IsEnabled) 'one queued action locks more clicks'
    Complete-DrWork @{Job='Low';Error='worker failure'}
    Show-DrChecks $script:Preflight
    Update-ActionButtonStates
    Assert-Check (-not $script:Pending -and -not $script:ManualLowVerified -and -not $script:IsEligible -and -not $ctrl.BtnLow.IsEnabled -and $ctrl.TxtBanner.Text -eq (T 'BannerBlocked')) 'worker failure clears stale state even on redraw'
    Complete-DrWork @{Job='Check';Check=(Get-DrPreflight);Task=Get-DrTask;Power='AC'}
    Assert-Check ($script:IsEligible -and -not $script:WorkerFault) 'fresh checks recover after worker error'
    Complete-DrWork @{Job='Check';Check=(Get-DrPreflight);Task=Get-DrTask;Power='AC';Reading=@{Error='mock invalid'}}
    Assert-Check ($script:HintKind -eq 'NoTelemetry' -and $ctrl.TxtActionHint.Text -match 'Telemetry unavailable' -and -not $ctrl.BtnInstallTask.IsEnabled) 'show unusable telemetry before manual switch'
    Complete-DrWork @{Job='Refresh';Power='AC';Reading=$low.Reading}
    Assert-Check ($script:HintKind -eq 'Ready' -and -not $ctrl.BtnInstallTask.IsEnabled) 'fresh telemetry alone cannot grant install'
    $script:Chassis=@(35)
    [DragonRangePublicSmu]::Reset()
    $blocked=Invoke-DrOperation Low
    Complete-DrWork @{Job='Low';Operation=$blocked;Reading=$null;Task=Get-DrTask;Power='AC'}
    Assert-Check (-not $script:IsEligible -and -not $ctrl.BtnLow.IsEnabled -and -not $ctrl.BtnFull.IsEnabled -and [DragonRangePublicSmu]::Writes -eq 0) 'fresh failed host check locks previously enabled buttons'
    Assert-Check ($blocked.Issue -eq 'PREFLIGHT_FAILED' -and (Get-DrCompatibilityReport) -match 'Ack=NotSent' -and (Get-DrCompatibilityReport) -notmatch 'Ack=Yes') 'preflight failure never implies send'
    Assert-Check ((Get-DrReport) -match 'Form=NonLaptop' -and (Get-DrReport) -match 'Chassis=35') 'updated GUI diagnostics'
    $row=$ctrl.PanelChecks.Children[1]
    Assert-Check ($ctrl.CheckDetails.Visibility -eq 'Visible') 'failed preflight opens details'
    Assert-Check ($row.Children.Count -eq 4 -and $row.Children[3].Content -eq (T 'IgnoreForm')) 'form-factor exception visible on rejected AMD platform'
    [DragonRangePublicSmu]::Reset()
    $check=Get-DrPreflight -ManualOverride
    Complete-DrWork @{Job='Check';Check=$check;Task=Get-DrTask;Power='AC'}
    Assert-Check ($script:IsEligible -and $ctrl.BtnLow.IsEnabled -and $ctrl.BtnFull.IsEnabled -and $ctrl.TxtBanner.Text -eq (T 'OverrideHint') -and [DragonRangePublicSmu]::Writes -eq 0) 'override rechecks and unlocks manual controls without sending'
    [DragonRangePublicSmu]::Samples=@(1.1,0.81,0.81)
    $trial=Invoke-DrOperation Low -ManualOverride
    Complete-DrWork @{Job='Low';Operation=$trial;Reading=$trial.Reading;Task=Get-DrTask;PowerBefore='AC';Power='AC'}
    Assert-Check ($trial.Outcome -eq 'Confirmed' -and -not $script:ManualLowVerified -and -not $ctrl.BtnInstallTask.IsEnabled) 'successful experimental Low cannot unlock automation'
    Assert-Check ((Get-DrCompatibilityReport) -match 'Policy=ManualOverride') 'override included in compatibility record'
    [DragonRangePublicSmu]::Reset()
    $trial=Invoke-DrOperation Full -ManualOverride
    Assert-Check ($trial.Outcome -eq 'Confirmed') 'experimental restore still rechecks the chip'
    [DragonRangePublicSmu]::Reset()
    $auto=Invoke-DrOperation Low -Automatic -ManualOverride
    Assert-Check ($auto.ExitCode -eq 1 -and $auto.Message -match 'limited to manual') 'automatic exception rejected'
    Assert-Rejected {Install-DrTask -ConfirmManualTest} 'NonLaptop'
    $standard=Invoke-DrOperation Low
    Assert-Check ($standard.ExitCode -eq 1 -and -not $standard.Check.ManualOverride) 'ordinary operations cannot inherit an override'
    foreach ($failure in 'Chip','Firmware','Mailbox','Driver','Vendor','Admin') {
        [DragonRangePublicSmu]::Reset()
        Reset-DrMockMachine
        $script:Chassis=@(3)
        switch ($failure) {
            'Chip' { [DragonRangePublicSmu]::Chip=16 }
            'Firmware' { [DragonRangePublicSmu]::Version=0x550100 }
            'Mailbox' { [DragonRangePublicSmu]::Rsp=0 }
            'Driver' { $script:RejectDriver=$true }
            'Vendor' { $script:MockVendor='GenuineIntel' }
            'Admin' { $script:MockAdmin=$false }
        }
        $trial=Invoke-DrOperation Low -ManualOverride
        Assert-Check ($trial.ExitCode -eq 1 -and [DragonRangePublicSmu]::Writes -eq 0) "exception cannot skip $failure check"
    }
    Reset-DrMockMachine
    $script:Chassis=@(3)
    $safeBin=$script:DrBin
    try {
        $script:DrBin=Join-Path $scratch 'bad.bin'
        [IO.File]::WriteAllText($script:DrBin,'bad')
        $trial=Invoke-DrOperation Low -ManualOverride
        Assert-Check ($trial.Message -match 'SHA-256 mismatch' -and [DragonRangePublicSmu]::Writes -eq 0) 'exception cannot skip module integrity'
    } finally { $script:DrBin=$safeBin }
    Complete-DrWork @{Job='Check';Check=(Get-DrPreflight);Task=Get-DrTask;Power='AC'}
    Assert-Check (-not $script:IsEligible -and -not $ctrl.BtnFull.IsEnabled -and (Get-DrCompatibilityReport) -match 'Policy=Standard') 'recheck resets exception'
    Assert-Check ($script:BatteryQueries -eq 0) 'no battery queries in preflight, readings, switching or automation'
    $win.Close()
    Write-Output "All $script:Checks checks passed."
} finally {
    # Only remove the fixture created in this invocation.
    $inside=[IO.Path]::GetFullPath((Join-Path $ScratchRoot ('DrTest_'+$token+'[1]')))
    if ([IO.Directory]::Exists($inside) -and [IO.Path]::GetFullPath($scratch) -eq $inside -and
        [IO.Path]::GetFileName($inside) -eq ('DrTest_'+$token+'[1]')) {
        Remove-Item -LiteralPath $inside -Recurse -Force -ErrorAction Stop
    }
}
