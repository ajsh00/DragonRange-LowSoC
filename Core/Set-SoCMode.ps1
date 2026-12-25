<#
.SYNOPSIS
    DragonRange-LowSoC Core CLI Engine (Public Release, Hardened Safety Gates).
    Sends AMD Dragon Range (Ryzen 7000HX) native volatile MP1 SMU AC/DC power state
    commands (0x69 = DC Low-SoC, 0x68 = AC Full) via Microsoft WHQL-signed PawnIO + RyzenSMU.bin.

    SAFETY GUARANTEES:
      - Zero BIOS / SPI Flash / UEFI NVRAM / EC writes (100% volatile; reboot restores stock).
      - Hard silicon gate: ONLY CodeName == 28 (Dragon Range) + SMU major 0x54 + laptop battery present.
      - Hard opcode whitelist: ONLY 0x68 and 0x69 allowed.
      - Synchronizes with HWiNFO64 / monitoring apps via Global\Access_PCI mutex.
#>
param(
    [ValidateSet('Low', 'Full', 'Status', 'Probe')]
    [string]$Mode = 'Status',
    [int]$DelaySeconds = 0,
    [switch]$Silent,
    [string]$LogFile = ''
)

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    $psExe = Join-Path $PSHOME 'powershell.exe'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-Mode', $Mode)
    if ($DelaySeconds -gt 0) { $argList += @('-DelaySeconds', $DelaySeconds) }
    if ($Silent)             { $argList += '-Silent' }
    if ($LogFile)            { $argList += @('-LogFile', "`"$LogFile`"") }
    try { Start-Process -FilePath $psExe -Verb RunAs -Wait -ArgumentList $argList } catch { exit 1 }
    exit 0
}

$ErrorActionPreference = 'Stop'
$binPath  = Join-Path $PSScriptRoot 'RyzenSMU.bin'
$taskName = 'DragonRange_AutoLowSoC'

function Say([string]$s, [string]$color = 'White') {
    if (-not $Silent) { Write-Host $s -ForegroundColor $color }
}

function Append-AutoLog([string]$line) {
    if (-not $LogFile) { return }
    try {
        $utf8Bom = [System.Text.UTF8Encoding]::new($true)
        $lines = New-Object System.Collections.Generic.List[string]
        if (Test-Path $LogFile) {
            foreach ($l in [System.IO.File]::ReadAllLines($LogFile)) {
                if ($l -ne '') { $lines.Add($l) }
            }
        }
        $lines.Add($line)
        if ($lines.Count -gt 60) {
            $lines = [System.Collections.Generic.List[string]]::new($lines.GetRange($lines.Count - 60, 60))
        }
        [System.IO.File]::WriteAllLines($LogFile, $lines, $utf8Bom)
    } catch {}
}

$cs = @"
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public class DrPmSnapshot {
    public uint PmVer;
    public bool KnownLayout;
    public float PptLimit;
    public float PptValue;
    public float TctlLimit;
    public float Tctl;
    public float CoreV;
    public float CoreI;
    public float CoreW;
    public float SocV;
    public float SocI;
    public float SocW;
    public float MiscV;
    public float MiscI;
    public float MiscW;
    public float RailSumW;
}

public class DrProbeResult {
    public long CodeName;
    public uint SmuVer;
    public uint Mp1Rsp;
    public uint Mp1Msg;
    public uint PmVer;
}

public static class DragonRangePublicSmu {
    private const uint DEVICE_TYPE = 41394u << 16;
    private const uint IOCTL_LOAD_BINARY = DEVICE_TYPE | (0x821u << 2);
    private const uint IOCTL_EXECUTE_FN  = DEVICE_TYPE | (0x841u << 2);
    private const int  FN_NAME_LEN = 32;

    // Verified from AMD Dragon Range AGESA SSDT (AMD\Vortex__) ALIB(0x01) -> A026 -> A011 -> A018
    private const uint MP1_MSG  = 0x03B10530u;
    private const uint MP1_RSP  = 0x03B1057Cu;
    private const uint MP1_ARG0 = 0x03B109C4u;

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern SafeFileHandle CreateFile(
        string lpFileName, uint dwDesiredAccess, uint dwShareMode,
        IntPtr lpSecurityAttributes, uint dwCreationDisposition,
        uint dwFlagsAndAttributes, IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool DeviceIoControl(
        SafeFileHandle hDevice, uint dwIoControlCode,
        byte[] lpInBuffer, uint nInBufferSize,
        byte[] lpOutBuffer, uint nOutBufferSize,
        out uint lpBytesReturned, IntPtr lpOverlapped);

    private static SafeFileHandle OpenAndLoad(string binPath) {
        if (!File.Exists(binPath)) throw new FileNotFoundException("RyzenSMU.bin not found", binPath);
        var h = CreateFile(@"\\?\GLOBALROOT\Device\PawnIO", 0xC0000000u, 3u, IntPtr.Zero, 3u, 0u, IntPtr.Zero);
        if (h.IsInvalid) {
            int err = Marshal.GetLastWin32Error();
            throw new IOException("Cannot open PawnIO device (Win32 error " + err + "). Please install official PawnIO.");
        }
        byte[] bin = File.ReadAllBytes(binPath);
        uint read;
        if (!DeviceIoControl(h, IOCTL_LOAD_BINARY, bin, (uint)bin.Length, null, 0u, out read, IntPtr.Zero)) {
            int err = Marshal.GetLastWin32Error();
            h.Dispose();
            throw new IOException("PawnIO rejected RyzenSMU.bin signature or failed to load (Win32 error " + err + ").");
        }
        return h;
    }

    private static long[] Exec(SafeFileHandle h, string fn, long[] input, int outCount) {
        byte[] inBuf = new byte[FN_NAME_LEN + input.Length * 8];
        byte[] nb = Encoding.ASCII.GetBytes(fn);
        Buffer.BlockCopy(nb, 0, inBuf, 0, Math.Min(FN_NAME_LEN - 1, nb.Length));
        if (input.Length > 0) Buffer.BlockCopy(input, 0, inBuf, FN_NAME_LEN, input.Length * 8);

        byte[] outBuf = outCount > 0 ? new byte[outCount * 8] : new byte[8];
        uint read;
        if (!DeviceIoControl(h, IOCTL_EXECUTE_FN, inBuf, (uint)inBuf.Length, outBuf, (uint)(outCount * 8), out read, IntPtr.Zero)) {
            int err = Marshal.GetLastWin32Error();
            throw new IOException("PawnIO Exec '" + fn + "' failed (Win32 error " + err + ").");
        }
        long[] res = new long[outCount];
        if (outCount > 0 && read > 0) Buffer.BlockCopy(outBuf, 0, res, 0, (int)Math.Min(read, (uint)(outCount * 8)));
        return res;
    }

    private static uint ReadSmuReg(SafeFileHandle h, uint addr) {
        return (uint)Exec(h, "ioctl_read_smu_register", new long[] { addr }, 1)[0];
    }

    private static void WriteSmuReg(SafeFileHandle h, uint addr, uint val) {
        Exec(h, "ioctl_write_smu_register", new long[] { addr, val }, 0);
    }

    private static Mutex AcquireMutex(string name) {
        bool created;
        var m = new Mutex(false, name, out created);
        bool locked = false;
        try {
            locked = m.WaitOne(8000);
        } catch (AbandonedMutexException) {
            locked = true;
        }
        if (!locked) { m.Dispose(); throw new TimeoutException("Timed out waiting for mutex " + name); }
        return m;
    }

    public static DrProbeResult Probe(string binPath) {
        using (var m = AcquireMutex(@"Global\Access_PCI"))
        using (var h = OpenAndLoad(binPath)) {
            try {
                var r = new DrProbeResult();
                r.CodeName = Exec(h, "ioctl_get_code_name", new long[0], 1)[0];
                r.SmuVer   = (uint)Exec(h, "ioctl_get_smu_version", new long[0], 1)[0];
                r.Mp1Rsp   = ReadSmuReg(h, MP1_RSP);
                r.Mp1Msg   = ReadSmuReg(h, MP1_MSG);
                try {
                    long[] pmInfo = Exec(h, "ioctl_resolve_pm_table", new long[0], 2);
                    r.PmVer = (uint)pmInfo[0];
                } catch {
                    r.PmVer = 0u;
                }
                return r;
            } finally {
                m.ReleaseMutex();
            }
        }
    }

    public static uint SendMp1(string binPath, uint msg) {
        // Hard opcode whitelist: ONLY Dragon Range native AC (0x68) and DC (0x69)
        if (msg != 0x68u && msg != 0x69u) {
            throw new ArgumentException("Blocked: Only Dragon Range AC/DC opcodes 0x68 and 0x69 are allowed.");
        }
        using (var m = AcquireMutex(@"Global\Access_PCI"))
        using (var h = OpenAndLoad(binPath)) {
            try {
                // Hard silicon gate: ONLY Dragon Range (CodeName == 28) & SMU major 0x54
                long codeName = Exec(h, "ioctl_get_code_name", new long[0], 1)[0];
                if (codeName != 28) {
                    throw new InvalidOperationException("Safety Gate Blocked: CPU CodeName=" + codeName + " is NOT Dragon Range (28). Desktop Raphael (16) and other CPUs are strictly blocked.");
                }
                uint smuVer = (uint)Exec(h, "ioctl_get_smu_version", new long[0], 1)[0];
                uint smuMajor = (smuVer >> 16) & 0xFFu;
                if (smuMajor != 0x54u) {
                    throw new InvalidOperationException(string.Format("Safety Gate Blocked: Unexpected SMU version 0x{0:X8} (expected Dragon Range 0x0054xxxx).", smuVer));
                }

                uint rsp = 0;
                for (int i = 0; i < 4096; i++) {
                    rsp = ReadSmuReg(h, MP1_RSP);
                    if (rsp != 0) break;
                }
                if (rsp == 0 || rsp == 0xFFFFFFFFu) {
                    throw new TimeoutException(string.Format("MP1 mailbox not ready before send (RSP=0x{0:X8}).", rsp));
                }

                WriteSmuReg(h, MP1_RSP, 0u);
                for (uint i = 0; i < 6; i++) {
                    WriteSmuReg(h, MP1_ARG0 + 4u * i, 0u);
                }
                WriteSmuReg(h, MP1_MSG, msg);

                rsp = 0;
                for (int i = 0; i < 4096; i++) {
                    rsp = ReadSmuReg(h, MP1_RSP);
                    if (rsp != 0) break;
                }
                return rsp;
            } finally {
                m.ReleaseMutex();
            }
        }
    }

    public static DrPmSnapshot ReadPmTable(string binPath) {
        using (var m = AcquireMutex(@"Global\Access_PCI"))
        using (var h = OpenAndLoad(binPath)) {
            try {
                long[] info = Exec(h, "ioctl_resolve_pm_table", new long[0], 2);
                uint ver = (uint)info[0];
                var s = new DrPmSnapshot();
                s.PmVer = ver;

                int offSvi3 = -1;
                if (ver == 0x540208u) {
                    offSvi3 = 0xBC;
                    s.KnownLayout = true;
                } else if (ver == 0x540108u || ver == 0x540005u) {
                    offSvi3 = 0xB8;
                    s.KnownLayout = true;
                } else {
                    s.KnownLayout = false;
                    return s;
                }

                Exec(h, "ioctl_update_pm_table", new long[0], 0);
                long[] raw = Exec(h, "ioctl_read_pm_table", new long[0], 300);
                byte[] bytes = new byte[raw.Length * 8];
                Buffer.BlockCopy(raw, 0, bytes, 0, bytes.Length);
                Func<int, float> f = off => BitConverter.ToSingle(bytes, off);

                s.PptLimit  = f(0x00);
                s.PptValue  = f(0x04);
                s.TctlLimit = f(0x28);
                s.Tctl      = f(0x2C);
                s.CoreV     = f(offSvi3 + 0x04);
                s.CoreI     = f(offSvi3 + 0x08);
                s.CoreW     = s.CoreV * s.CoreI;
                s.SocV      = f(offSvi3 + 0x18);
                s.SocI      = f(offSvi3 + 0x1C);
                s.SocW      = s.SocV * s.SocI;
                s.MiscV     = f(offSvi3 + 0x2C);
                s.MiscI     = f(offSvi3 + 0x30);
                s.MiscW     = s.MiscV * s.MiscI;
                s.RailSumW  = s.CoreW + s.SocW + s.MiscW;
                return s;
            } finally {
                m.ReleaseMutex();
            }
        }
    }
}
"@

function Assert-LaptopFormFactor {
    $bat = Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue
    if (-not $bat) {
        throw 'Safety Gate Blocked: No laptop battery detected (Win32_Battery is empty). Desktop PCs are strictly blocked.'
    }
}

function Print-PmSnapshot($pm) {
    if (-not $pm.KnownLayout) {
        Say ("  PM Table 版本 0x{0:X6} 暂未收录布局，请使用 HWiNFO64 查看实时电压/功耗。" -f $pm.PmVer) 'Yellow'
        return
    }
    $isLow = ($pm.SocV -le 0.95)
    $modeLabel = if ($isLow) { 'LOW_SoC (省电低功耗态 / Low-Power SoC)' } else { 'FULL_AC (满血 AC 态 / Full AC)' }
    $modeColor = if ($isLow) { 'Green' } else { 'Yellow' }
    Say ("  当前 SoC 状态 / Mode : {0}" -f $modeLabel) $modeColor
    Say ("  CPU SoC (SVI3)       : {0:F2} W  ({1:F3} V / {2:F2} A)" -f $pm.SocW, $pm.SocV, $pm.SocI) $modeColor
    Say ("  CPU Core (SVI3)      : {0:F2} W  ({1:F3} V / {2:F2} A)" -f $pm.CoreW, $pm.CoreV, $pm.CoreI) 'White'
    Say ("  CPU MISC (SVI3)      : {0:F2} W  ({1:F3} V / {2:F2} A)" -f $pm.MiscW, $pm.MiscV, $pm.MiscI) 'White'
    Say ("  瞬时总功耗(C+S+M)    : {0:F2} W  (SMU PPT: {1:F2} / {2:F0} W)" -f $pm.RailSumW, $pm.PptValue, $pm.PptLimit) 'Cyan'
    Say ("  CPU 温度 (Tctl)      : {0:F1} °C  (Limit {1:F0} °C, PMVer=0x{2:X6})" -f $pm.Tctl, $pm.TctlLimit, $pm.PmVer) 'White'
}

$scriptMutex  = $null
$scriptLocked = $false
$exitCode     = 0

try {
    if ($DelaySeconds -gt 0) {
        Start-Sleep -Seconds $DelaySeconds
    }

    $created = $false
    $scriptMutex = New-Object System.Threading.Mutex($false, 'Global\DragonRange_SoCMode', [ref]$created)
    try {
        $scriptLocked = $scriptMutex.WaitOne(15000)
    } catch [System.Threading.AbandonedMutexException] {
        $scriptLocked = $true
    }
    if (-not $scriptLocked) {
        throw 'Timed out waiting for Global\DragonRange_SoCMode mutex.'
    }

    $svc = Get-Service -Name 'PawnIO' -ErrorAction SilentlyContinue
    if (-not $svc) {
        throw 'PawnIO driver is not installed. Download official WHQL-signed PawnIO from https://github.com/namazso/PawnIO.Setup/releases'
    }
    if ($svc.Status -ne 'Running') {
        Start-Service -Name 'PawnIO' -ErrorAction Stop
    }

    if (-not ('DragonRangePublicSmu' -as [type])) {
        Add-Type -TypeDefinition $cs -Language CSharp -ErrorAction Stop
    }

    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    if ($Mode -eq 'Probe') {
        $p = [DragonRangePublicSmu]::Probe($binPath)
        $line = ("CodeName={0} SmuVer=0x{1:X8} MP1_RSP=0x{2:X8} MP1_MSG=0x{3:X8} PMVer=0x{4:X6}" -f $p.CodeName, $p.SmuVer, $p.Mp1Rsp, $p.Mp1Msg, $p.PmVer)
        Say ("PROBE OK: {0}" -f $line) 'Cyan'
        Append-AutoLog ("{0} | Mode=Probe | {1}" -f $ts, $line)
    }
    elseif ($Mode -eq 'Low') {
        Assert-LaptopFormFactor
        Say '=== 切换至省电低功耗 SoC 态 / Switching to LOW_SoC (MP1 0x69) ===' 'Cyan'
        $rsp = [DragonRangePublicSmu]::SendMp1($binPath, 0x69)
        if ($rsp -ne 1) { throw ("MP1 0x69 returned non-OK status 0x{0:X8}" -f $rsp) }
        Say '  [OK] MP1 0x69 -> RSP=0x01 (SMU_OK)，等待 3 秒采样实时遥测...' 'Green'
        Start-Sleep -Milliseconds $(if ($Silent) { 3000 } else { 3500 })
        $pm = [DragonRangePublicSmu]::ReadPmTable($binPath)
        Print-PmSnapshot $pm
        if ($pm.KnownLayout) {
            Append-AutoLog ("{0} | Mode=Low  | MP1 0x69 -> SMU_OK | SoC={1:F2}W({2:F3}V/{3:F2}A) Core={4:F2}W MISC={5:F2}W Sum={6:F2}W Tctl={7:F1}C" -f $ts, $pm.SocW, $pm.SocV, $pm.SocI, $pm.CoreW, $pm.MiscW, $pm.RailSumW, $pm.Tctl)
        } else {
            Append-AutoLog ("{0} | Mode=Low  | MP1 0x69 -> SMU_OK | PMVer=0x{1:X6} (unknown layout)" -f $ts, $pm.PmVer)
        }
    }
    elseif ($Mode -eq 'Full') {
        Assert-LaptopFormFactor
        Say '=== 恢复满血 AC 态 / Restoring FULL_AC (MP1 0x68) ===' 'Cyan'
        $rsp = [DragonRangePublicSmu]::SendMp1($binPath, 0x68)
        if ($rsp -ne 1) { throw ("MP1 0x68 returned non-OK status 0x{0:X8}" -f $rsp) }
        Say '  [OK] MP1 0x68 -> RSP=0x01 (SMU_OK)，等待 3 秒采样实时遥测...' 'Yellow'
        Start-Sleep -Milliseconds $(if ($Silent) { 3000 } else { 3500 })
        $pm = [DragonRangePublicSmu]::ReadPmTable($binPath)
        Print-PmSnapshot $pm
        if ($pm.KnownLayout) {
            Append-AutoLog ("{0} | Mode=Full | MP1 0x68 -> SMU_OK | SoC={1:F2}W({2:F3}V/{3:F2}A) Core={4:F2}W MISC={5:F2}W Sum={6:F2}W Tctl={7:F1}C" -f $ts, $pm.SocW, $pm.SocV, $pm.SocI, $pm.CoreW, $pm.MiscW, $pm.RailSumW, $pm.Tctl)
        } else {
            Append-AutoLog ("{0} | Mode=Full | MP1 0x68 -> SMU_OK | PMVer=0x{1:X6} (unknown layout)" -f $ts, $pm.PmVer)
        }
    }
    elseif ($Mode -eq 'Status') {
        Say '=== Dragon Range 7000HX 实时硬件状态 / Live Hardware Status ===' 'Cyan'
        $pm = [DragonRangePublicSmu]::ReadPmTable($binPath)
        Print-PmSnapshot $pm

        Say "`n--- 电源与自动任务状态 / Power & Auto-Task ---" 'Cyan'
        $acDev = Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -like 'ACPI\ACPI0003*' } | Select-Object -First 1
        if ($acDev) {
            Say ("  Microsoft AC Adapter : {0} ({1})" -f $acDev.Status, $acDev.ConfigManagerErrorCode) 'White'
        }
        $bat = Get-CimInstance -Namespace root\wmi -ClassName BatteryStatus -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($bat) {
            Say ("  PowerOnline          : {0}  (Charge={1} mW, Discharge={2} mW)" -f $bat.PowerOnline, $bat.ChargeRate, $bat.DischargeRate) 'White'
        }
        $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        if ($task) {
            $tInfo = Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction SilentlyContinue
            Say ("  自动省电计划任务     : 已安装 / Installed ({0}, LastResult={1})" -f $task.State, $tInfo.LastTaskResult) 'Green'
        } else {
            Say '  自动省电计划任务     : 未安装 / Not Installed' 'Yellow'
        }
    }
}
catch {
    $exitCode = 1
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    Say ("`n[ERROR] {0}" -f $_.Exception.Message) 'Red'
    Append-AutoLog ("{0} | Mode={1} | ERROR: {2}" -f $ts, $Mode, $_.Exception.Message)
}
finally {
    if ($scriptLocked -and $scriptMutex) {
        try { $scriptMutex.ReleaseMutex() } catch {}
    }
    if ($scriptMutex) { $scriptMutex.Dispose() }
}

if (-not $Silent) {
    Write-Host ''
    Read-Host '按回车键关闭窗口 / Press Enter to close' | Out-Null
}
exit $exitCode
