# Runs outside the dispatcher. Only data crosses the thread boundary.
param(
    [ValidateSet('Check','Refresh','Low','Full','Install','Remove','EnableAC')][string]$Job,
    [switch]$Restore, [switch]$SelfTest, [switch]$ConfirmManualTest, [switch]$ManualOverride,
    [Nullable[uint32]]$ExpectedPm
)
$ErrorActionPreference='Stop'
# Reject invalid combinations before loading any helper or touching a device.
if (-not $Job) { throw 'A GUI job is required.' }
if ($SelfTest -and $Job -ne 'Check') { throw 'SelfTest only supports Check.' }
if ($Job -eq 'Refresh' -and $null -eq $ExpectedPm) { throw 'Refresh requires a checked PM version.' }
. (Join-Path $PSScriptRoot 'SoC.Common.ps1')
. (Join-Path $PSScriptRoot 'TaskManager.ps1')
$answer = [pscustomobject]@{
    Job=$Job; Task=$null; Receipt=$false; Check=$null; Reading=$null
    Operation=$null; Removal=$null; Error=''; Warning=''; Power='Unknown'; PowerBefore='Unknown'
}
try {
    if ($ManualOverride -and ($SelfTest -or $Job -notin @('Check','Low','Full'))) {
        throw 'Manual form factor exception does not apply to this operation.'
    }
    if ($Job -eq 'EnableAC') {
        $adapter = Get-DrAcDevice
        if ((Get-DrAdapterState $adapter) -ne 'Disabled') { throw 'AC adapter is not disabled.' }
        Enable-PnpDevice -InstanceId $adapter.InstanceId -Confirm:$false -ErrorAction Stop
    }
    if ($Job -in @('Check','EnableAC')) {
        $c=Get-DrPreflight -SelfTest:$SelfTest -ManualOverride:$ManualOverride
        $bios=try { Get-CimInstance -ClassName Win32_BIOS -Property SMBIOSBIOSVersion -ErrorAction Stop } catch { $null }
        $c | Add-Member -NotePropertyMembers @{
            Adapter=Get-DrAdapterState (Get-DrAcDevice)
            Bios=[string]$bios.SMBIOSBIOSVersion
            Vortex=Test-Path -LiteralPath 'HKLM:\HARDWARE\ACPI\SSDT\AMD\Vortex__'
            SecureBoot=(Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -ErrorAction SilentlyContinue).UEFISecureBootEnabled
            Monitor=[bool](Get-Process -Name HWiNFO64,HWiNFO32 -ErrorAction SilentlyContinue)
            Tuning=[bool](Get-Process -Name 'Universal x86 Tuning Utility','UXTU','AMD Ryzen Master' -ErrorAction SilentlyContinue)
            Services=@((Get-Service -Name 'vgc','FACEITService' -ErrorAction SilentlyContinue) | ForEach-Object { $_.Name })
        }
        if (-not (Get-DrBlockReason $c)) { $answer.Reading=Get-DrReading -ExpectedPm $c.Probe.PmVer }
        $answer.Check = $c
    } elseif ($Job -eq 'Refresh') {
        if (-not (Test-DrAdmin)) { throw 'Administrator privileges required.' }
        Initialize-DrBridge
        $answer.Reading = Get-DrReading -ExpectedPm $ExpectedPm
    } elseif ($Job -in @('Low','Full')) {
        $answer.PowerBefore = Get-DrPower
        $answer.Operation = Invoke-DrOperation -Mode $Job -ManualOverride:$ManualOverride
        $answer.Reading = $answer.Operation.Reading
    } elseif ($Job -eq 'Install') {
        Install-DrTask -ConfirmManualTest:$ConfirmManualTest
        $answer.Reading = Get-DrReading
    } elseif ($Job -eq 'Remove') {
        $answer.Removal = Uninstall-DrTask -RestoreFullAC:$Restore
        $answer.Reading = $answer.Removal.Reading
    }
} catch { $answer.Error = $_.Exception.GetBaseException().Message }
$answer.Power = Get-DrPower
if ($Job -ne 'Refresh') {
    # An optional status failure must never discard a completed command.
    try {
        $answer.Task = Get-DrTask
        $answer.Receipt = Test-DrReceipt
    } catch { $answer.Warning = 'Task status: ' + $_.Exception.GetBaseException().Message }
}
return $answer
