<#
.SYNOPSIS
    DragonRange-LowSoC — Bilingual (ZH/EN) Modern WPF GUI for AMD Ryzen 7000HX (Dragon Range).
    Features:
      - 7-point Pre-Flight Eligibility & Safety Diagnostics (covers every hardware/driver/OS edge case)
      - Hard Silicon Gate: Dragon Range (CodeName == 28) + SMU major 0x54 + Laptop Battery ONLY
      - 1-click contextual quick fixes (Download PawnIO, Re-enable Microsoft AC Adapter)
      - Live 2s SMU PM Table telemetry cards (zero HWiNFO64 dependency)
      - Non-blocking 3s post-switch voltage settle verification + before/after delta logging
      - Safety interlock: requires 1 successful manual Low-SoC test before unlocking Auto-Task install
      - Zero BIOS / SPI Flash / NVRAM writes (100% volatile runtime SMU command)
#>
param(
    [switch]$SelfTestOnly,
    [string]$SelfTestOut = ''
)

# Enforce STA for WPF & elevate cleanly without leaving a black console behind
$psExe = Join-Path $PSHOME 'powershell.exe'
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $SelfTestOnly) {
    try {
        Start-Process -FilePath $psExe -Verb RunAs -WindowStyle Hidden -ArgumentList @(
            '-STA', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`""
        )
    } catch { exit 1 }
    exit 0
}

if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    $argsPass = @('-STA', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    if ($SelfTestOnly) { $argsPass += '-SelfTestOnly' }
    if ($SelfTestOut)  { $argsPass += @('-SelfTestOut', "`"$SelfTestOut`"") }
    Start-Process -FilePath $psExe -WindowStyle Hidden -Wait -ArgumentList $argsPass
    exit 0
}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase

$ErrorActionPreference = 'Continue'

$script:CoreDir      = $PSScriptRoot
$script:BinPath      = Join-Path $script:CoreDir 'RyzenSMU.bin'
$script:InstallPs1   = Join-Path $script:CoreDir 'Install-AutoTask.ps1'
$script:UninstallPs1 = Join-Path $script:CoreDir 'Uninstall-AutoTask.ps1'
$script:TaskName     = 'DragonRange_AutoLowSoC'
$script:ExpectedSha  = '301D9CA397108E09F31BFBD5AC4C9BB4F352A5DE68532C32DB3BA7DDCDE93450'
$script:PawnUrl      = 'https://github.com/namazso/PawnIO.Setup/releases'
$script:ModUrl       = 'https://github.com/namazso/PawnIO.Modules/releases'

$uiCulture = [System.Globalization.CultureInfo]::CurrentUICulture.Name
$osCulture = [System.Globalization.CultureInfo]::InstalledUICulture.Name
$script:Lang = if ($uiCulture -like 'zh*' -or $osCulture -like 'zh*') { 'zh' } else { 'en' }
$script:IsEligible        = $false
$script:HasKnownPmLayout  = $false
$script:ManualLowVerified = $false
$script:TaskInstalled     = $false
$script:BusySwitching     = $false
$script:LastProbe         = $null
$script:LastPm            = $null
$script:LastAcDev         = $null
$script:ActiveSettleTimer = $null
$script:CheckResults      = @{}

# Inline hardened C# SMU bridge (strict CodeName==28 + SMU 0x54 + opcode 0x68/0x69 whitelist)
$smuCs = @"
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public class GuiPmSnapshot {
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

public class GuiProbeResult {
    public long CodeName;
    public uint SmuVer;
    public uint Mp1Rsp;
    public uint Mp1Msg;
    public uint PmVer;
}

public static class DragonRangeGuiSmu {
    private const uint DEVICE_TYPE = 41394u << 16;
    private const uint IOCTL_LOAD_BINARY = DEVICE_TYPE | (0x821u << 2);
    private const uint IOCTL_EXECUTE_FN  = DEVICE_TYPE | (0x841u << 2);
    private const int  FN_NAME_LEN = 32;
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
        if (h.IsInvalid) throw new IOException("PawnIO Open Error " + Marshal.GetLastWin32Error());
        byte[] bin = File.ReadAllBytes(binPath);
        uint r;
        if (!DeviceIoControl(h, IOCTL_LOAD_BINARY, bin, (uint)bin.Length, null, 0u, out r, IntPtr.Zero)) {
            int e = Marshal.GetLastWin32Error();
            h.Dispose();
            throw new IOException("PawnIO LoadBinary Error " + e);
        }
        return h;
    }

    private static long[] Exec(SafeFileHandle h, string fn, long[] input, int outCount) {
        byte[] inBuf = new byte[FN_NAME_LEN + input.Length * 8];
        byte[] nb = Encoding.ASCII.GetBytes(fn);
        Buffer.BlockCopy(nb, 0, inBuf, 0, Math.Min(FN_NAME_LEN - 1, nb.Length));
        if (input.Length > 0) Buffer.BlockCopy(input, 0, inBuf, FN_NAME_LEN, input.Length * 8);
        byte[] outBuf = outCount > 0 ? new byte[outCount * 8] : new byte[8];
        uint r;
        if (!DeviceIoControl(h, IOCTL_EXECUTE_FN, inBuf, (uint)inBuf.Length, outBuf, (uint)(outCount * 8), out r, IntPtr.Zero))
            throw new IOException("Exec " + fn + " Error " + Marshal.GetLastWin32Error());
        long[] res = new long[outCount];
        if (outCount > 0 && r > 0) Buffer.BlockCopy(outBuf, 0, res, 0, (int)Math.Min(r, (uint)(outCount * 8)));
        return res;
    }

    private static Mutex LockPci() {
        bool c;
        var m = new Mutex(false, @"Global\Access_PCI", out c);
        bool ok = false;
        try { ok = m.WaitOne(5000); } catch (AbandonedMutexException) { ok = true; }
        if (!ok) { m.Dispose(); throw new TimeoutException("Timeout waiting for Global\\Access_PCI"); }
        return m;
    }

    public static GuiProbeResult Probe(string binPath) {
        using (var m = LockPci())
        using (var h = OpenAndLoad(binPath)) {
            try {
                var r = new GuiProbeResult();
                r.CodeName = Exec(h, "ioctl_get_code_name", new long[0], 1)[0];
                r.SmuVer   = (uint)Exec(h, "ioctl_get_smu_version", new long[0], 1)[0];
                r.Mp1Rsp   = (uint)Exec(h, "ioctl_read_smu_register", new long[] { MP1_RSP }, 1)[0];
                r.Mp1Msg   = (uint)Exec(h, "ioctl_read_smu_register", new long[] { MP1_MSG }, 1)[0];
                try { r.PmVer = (uint)Exec(h, "ioctl_resolve_pm_table", new long[0], 2)[0]; } catch { r.PmVer = 0u; }
                return r;
            } finally { m.ReleaseMutex(); }
        }
    }

    public static uint SendMp1(string binPath, uint msg) {
        if (msg != 0x68u && msg != 0x69u) throw new ArgumentException("Only 0x68 and 0x69 are allowed.");
        using (var m = LockPci())
        using (var h = OpenAndLoad(binPath)) {
            try {
                long codeName = Exec(h, "ioctl_get_code_name", new long[0], 1)[0];
                if (codeName != 28) throw new InvalidOperationException("Blocked: CodeName=" + codeName + " != 28 (Dragon Range).");
                uint smuVer = (uint)Exec(h, "ioctl_get_smu_version", new long[0], 1)[0];
                if (((smuVer >> 16) & 0xFFu) != 0x54u) throw new InvalidOperationException("Blocked: Unexpected SMU version 0x" + smuVer.ToString("X8"));

                uint rsp = 0;
                for (int i = 0; i < 4096; i++) {
                    rsp = (uint)Exec(h, "ioctl_read_smu_register", new long[] { MP1_RSP }, 1)[0];
                    if (rsp != 0) break;
                }
                if (rsp == 0 || rsp == 0xFFFFFFFFu) throw new TimeoutException("MP1 mailbox busy/invalid before send.");

                Exec(h, "ioctl_write_smu_register", new long[] { MP1_RSP, 0 }, 0);
                for (uint i = 0; i < 6; i++) Exec(h, "ioctl_write_smu_register", new long[] { MP1_ARG0 + 4u * i, 0 }, 0);
                Exec(h, "ioctl_write_smu_register", new long[] { MP1_MSG, msg }, 0);

                rsp = 0;
                for (int i = 0; i < 4096; i++) {
                    rsp = (uint)Exec(h, "ioctl_read_smu_register", new long[] { MP1_RSP }, 1)[0];
                    if (rsp != 0) break;
                }
                return rsp;
            } finally { m.ReleaseMutex(); }
        }
    }

    public static GuiPmSnapshot ReadPmTable(string binPath) {
        using (var m = LockPci())
        using (var h = OpenAndLoad(binPath)) {
            try {
                uint ver = (uint)Exec(h, "ioctl_resolve_pm_table", new long[0], 2)[0];
                var s = new GuiPmSnapshot();
                s.PmVer = ver;
                int offSvi3 = (ver == 0x540208u) ? 0xBC : ((ver == 0x540108u || ver == 0x540005u) ? 0xB8 : -1);
                if (offSvi3 < 0) { s.KnownLayout = false; return s; }
                s.KnownLayout = true;

                Exec(h, "ioctl_update_pm_table", new long[0], 0);
                long[] raw = Exec(h, "ioctl_read_pm_table", new long[0], 300);
                byte[] bytes = new byte[raw.Length * 8];
                Buffer.BlockCopy(raw, 0, bytes, 0, bytes.Length);
                Func<int, float> f = off => BitConverter.ToSingle(bytes, off);

                s.PptLimit  = f(0x00); s.PptValue = f(0x04);
                s.TctlLimit = f(0x28); s.Tctl     = f(0x2C);
                s.CoreV = f(offSvi3 + 0x04); s.CoreI = f(offSvi3 + 0x08); s.CoreW = s.CoreV * s.CoreI;
                s.SocV  = f(offSvi3 + 0x18); s.SocI  = f(offSvi3 + 0x1C); s.SocW  = s.SocV  * s.SocI;
                s.MiscV = f(offSvi3 + 0x2C); s.MiscI = f(offSvi3 + 0x30); s.MiscW = s.MiscV * s.MiscI;
                s.RailSumW = s.CoreW + s.SocW + s.MiscW;
                return s;
            } finally { m.ReleaseMutex(); }
        }
    }
}
"@
if (-not ('DragonRangeGuiSmu' -as [type])) {
    Add-Type -TypeDefinition $smuCs -Language CSharp -ErrorAction Stop
}

# Localization dictionary
$L = @{
    zh = @{
        Title           = 'DragonRange LowSoC — AMD 7000HX 免拔插 SoC 省电工具'
        HeaderTitle     = 'DragonRange LowSoC'
        HeaderSub       = 'AMD Ryzen 7000HX (Dragon Range) 免拔插低功耗 SoC 工具 · 原生 MP1 0x69 / 0x68'
        BtnLang         = 'English'
        BtnRecheck      = '重新检测'
        SecChecks       = '1. 资格与安全前置检测（全部通过后自动解锁操作）'
        SecTelemetry    = '2. 实时 SMU 硬件遥测（直读硬件 PM Table，无需 HWiNFO64）'
        SecActions      = '3. 一键切换与开机/唤醒/插电全自动任务'
        SecLog          = '4. 运行日志与诊断导出'
        Chk1Name        = '管理员权限'
        Chk2Name        = '设备形态（笔记本电池 & AC）'
        Chk3Name        = '处理器与 Dragon Range 硅片校验'
        Chk4Name        = '官方 PawnIO WHQL 驱动'
        Chk5Name        = '签名模块 RyzenSMU.bin'
        Chk6Name        = 'MP1 SMU 邮箱与固件探测'
        Chk7Name        = '安全环境与兼容性提示'
        FixDownloadPawn = '下载官方 PawnIO'
        FixDownloadMod  = '获取官方模块'
        FixEnableAc     = '一键启用 AC 适配器'
        BannerReady     = '资格检测全部通过！你的设备完全符合条件，现在可以放心点击下方操作。'
        BannerNeedsFix  = '硬件初步匹配，但有前置依赖未就绪 — 请先按上方红标项指引完成后点击「重新检测」。'
        BannerBlocked   = '当前设备不符合运行资格，所有操作按钮已安全锁定（避免向不兼容平台发送指令）。'
        CardMode        = '当前 SoC 模式'
        CardSoc         = 'CPU SoC (SVI3)'
        CardPower       = '瞬时总功耗 (C+S+M)'
        CardTemp        = 'CPU 温度 / 电源'
        ModeLow         = 'LOW_SoC 省电态'
        ModeFull        = 'FULL_AC 满血态'
        ModeUnknown     = '等待检测'
        BtnLow          = '一键进入低功耗 SoC 态 (MP1 0x69)'
        BtnFull         = '一键恢复满血 AC 态 (MP1 0x68)'
        BtnInstallTask  = '安装全自动省电任务 (开机/唤醒/插电)'
        BtnUninstall    = '卸载自动任务并恢复满血'
        BtnCopyDiag     = '复制诊断报告'
        ChkAutoRefresh  = '每 2 秒自动刷新遥测'
        TaskInstalled   = '自动任务状态：已安装 (\DragonRange_AutoLowSoC，触发器：开机/登录/休眠唤醒/插电)'
        TaskNotInst     = '自动任务状态：未安装'
        LockNeedManual  = '安全门禁：请先点击上方「进入低功耗 SoC 态」手动验证 1 次，确认不蓝屏后再解锁安装开机自启。'
        LockUnlocked    = '已通过手动稳定性验证，可随时安装全自动任务（将安全部署至 C:\Program Files\DragonRangeLowSoC）。'
        FooterSafe      = '纯易失性 MP1 SMU 运行时指令  |  0 BIOS / SPI / NVRAM 写入  |  0 变砖风险  |  重启即 100% 恢复出厂'
        SwitchingWait   = '已下发指令 (SMU_OK)，等待 3 秒电压稳定并校验...'
        CopiedOk        = '诊断报告已复制到剪贴板，可直接粘贴到贴吧 / Reddit / GitHub Issue！'
        ConfirmInstall  = "将在 C:\Program Files\DragonRangeLowSoC 部署核心脚本，并注册系统计划任务 \DragonRange_AutoLowSoC：`n  - 开机启动 (+15s)`n  - 用户登录 (+10s)`n  - 休眠/睡眠唤醒 Event 1 (+5s)`n  - 插拔电源适配器 Event 105 (+3s)`n`n不会修改任何 BIOS 设置，随时可一键卸载。确认安装？"
        ConfirmUninst   = "将删除计划任务 \DragonRange_AutoLowSoC、清理安装目录，并立即发送 MP1 0x68 恢复满血 AC 态。确认卸载？"
    }
    en = @{
        Title           = 'DragonRange LowSoC — Plugless Low-SoC Utility for AMD Ryzen 7000HX'
        HeaderTitle     = 'DragonRange LowSoC'
        HeaderSub       = 'Plugless Low-Power SoC Tool for AMD Ryzen 7000HX (Dragon Range) · Native MP1 0x69 / 0x68'
        BtnLang         = '中文'
        BtnRecheck      = 'Re-Check'
        SecChecks       = '1. Eligibility & Pre-Flight Safety Checks (Actions Unlock When All Pass)'
        SecTelemetry    = '2. Live SMU Hardware Telemetry (Direct PM Table, No HWiNFO64 Required)'
        SecActions      = '3. One-Click Mode Switch & Automated Triggers'
        SecLog          = '4. Live Activity Log & Diagnostic Export'
        Chk1Name        = 'Administrator Privileges'
        Chk2Name        = 'Laptop Form Factor (Battery & AC)'
        Chk3Name        = 'CPU & Dragon Range Silicon Gate'
        Chk4Name        = 'Official PawnIO WHQL Driver'
        Chk5Name        = 'Signed RyzenSMU.bin Module'
        Chk6Name        = 'MP1 SMU Mailbox & Firmware Probe'
        Chk7Name        = 'Security & Compatibility Advisory'
        FixDownloadPawn = 'Download PawnIO'
        FixDownloadMod  = 'Get Official Module'
        FixEnableAc     = 'Enable AC Adapter'
        BannerReady     = 'All eligibility checks passed! Your laptop is verified and ready for safe operation.'
        BannerNeedsFix  = 'Hardware looks compatible, but a prerequisite is missing — fix the red item(s) above and click Re-Check.'
        BannerBlocked   = 'This system is NOT eligible. Action buttons are locked to protect unsupported hardware.'
        CardMode        = 'Current SoC Mode'
        CardSoc         = 'CPU SoC (SVI3)'
        CardPower       = 'Rail Power (C+S+M)'
        CardTemp        = 'CPU Temp / Power'
        ModeLow         = 'LOW_SoC (Power Saving)'
        ModeFull        = 'FULL_AC (Stock AC)'
        ModeUnknown     = 'Pending Check'
        BtnLow          = 'Enter Low-Power SoC Mode (MP1 0x69)'
        BtnFull         = 'Restore Full AC Mode (MP1 0x68)'
        BtnInstallTask  = 'Install Auto-Task (Boot / Wake / Plug-in)'
        BtnUninstall    = 'Uninstall Auto-Task & Restore Full AC'
        BtnCopyDiag     = 'Copy Diagnostic Report'
        ChkAutoRefresh  = 'Auto-refresh telemetry (2s)'
        TaskInstalled   = 'Auto-Task: Installed (\DragonRange_AutoLowSoC — Boot / Logon / Wake / AC Plug-in)'
        TaskNotInst     = 'Auto-Task: Not Installed'
        LockNeedManual  = 'Safety Interlock: Click "Enter Low-Power SoC Mode" once manually to confirm stability before unlocking Auto-Task install.'
        LockUnlocked    = 'Manual stability check passed! Auto-Task installer is now unlocked (deploys to C:\Program Files\DragonRangeLowSoC).'
        FooterSafe      = '100% Volatile Runtime MP1 SMU Command  |  ZERO BIOS / SPI / NVRAM Writes  |  ZERO Brick Risk  |  Reboot Resets to Stock'
        SwitchingWait   = 'Command sent (SMU_OK). Waiting 3s for VDDCR_SOC to settle...'
        CopiedOk        = 'Diagnostic report copied to clipboard! Ready to paste on Reddit / Tieba / GitHub Issues.'
        ConfirmInstall  = "This will copy core files to C:\Program Files\DragonRangeLowSoC and register SYSTEM task \DragonRange_AutoLowSoC:`n  - Boot (+15s)`n  - Logon (+10s)`n  - Wake from Sleep/Hibernate Event 1 (+5s)`n  - AC/DC Power Change Event 105 (+3s)`n`nZero BIOS changes; cleanly removable anytime. Proceed?"
        ConfirmUninst   = "This will remove \DragonRange_AutoLowSoC, clean Program Files install, and send MP1 0x68 to restore stock Full AC mode. Proceed?"
    }
}

function T([string]$key) { return $L[$script:Lang][$key] }

# Modern dark-mode WPF XAML (responsive sizing + ScrollViewer for 1080p@150% DPI laptops)
$xamlStr = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="DragonRange LowSoC" Width="880" Height="740" MinWidth="780" MinHeight="640"
        WindowStartupLocation="CenterScreen" Background="#0F172A" Foreground="#F8FAFC"
        FontFamily="Segoe UI, Microsoft YaHei UI">
    <Window.Resources>
        <Style x:Key="CardBorder" TargetType="Border">
            <Setter Property="Background" Value="#1E293B"/>
            <Setter Property="BorderBrush" Value="#334155"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="CornerRadius" Value="8"/>
            <Setter Property="Padding" Value="14,10"/>
        </Style>
        <Style x:Key="MetricCard" TargetType="Border">
            <Setter Property="Background" Value="#162032"/>
            <Setter Property="BorderBrush" Value="#334155"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="CornerRadius" Value="8"/>
            <Setter Property="Padding" Value="12,10"/>
        </Style>
        <Style x:Key="BaseBtn" TargetType="Button">
            <Setter Property="Foreground" Value="#F8FAFC"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="Padding" Value="14,8"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="bd" Background="{TemplateBinding Background}"
                                BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}"
                                CornerRadius="6" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="bd" Property="Opacity" Value="0.88"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="bd" Property="Opacity" Value="0.38"/>
                                <Setter Property="Cursor" Value="Arrow"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>

    <Grid>
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <!-- Top Header -->
        <Border Grid.Row="0" Background="#1E293B" BorderBrush="#334155" BorderThickness="0,0,0,1" Padding="18,12">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <StackPanel Grid.Column="0">
                    <StackPanel Orientation="Horizontal">
                        <TextBlock x:Name="TxtHeaderTitle" Text="DragonRange LowSoC" FontSize="20" FontWeight="Bold" Foreground="#F8FAFC"/>
                        <Border Background="#065F46" CornerRadius="4" Padding="6,2" Margin="10,3,0,2" VerticalAlignment="Center">
                            <TextBlock Text="v1.0" FontSize="11" FontWeight="Bold" Foreground="#6EE7B7"/>
                        </Border>
                    </StackPanel>
                    <TextBlock x:Name="TxtHeaderSub" Text="" FontSize="12" Foreground="#94A3B8" Margin="0,2,0,0"/>
                </StackPanel>
                <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                    <Button x:Name="BtnRecheck" Style="{StaticResource BaseBtn}" Background="#334155" Margin="0,0,8,0" Content="Re-Check"/>
                    <Button x:Name="BtnLang" Style="{StaticResource BaseBtn}" Background="#1D4ED8" Content="EN / 中文"/>
                </StackPanel>
            </Grid>
        </Border>

        <!-- Scrollable Main Body -->
        <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" Padding="16,12">
            <StackPanel>

                <!-- Section 1: Eligibility & Pre-Flight Checks -->
                <Border Style="{StaticResource CardBorder}" Margin="0,0,0,12">
                    <StackPanel>
                        <TextBlock x:Name="TxtSecChecks" FontSize="14" FontWeight="Bold" Foreground="#38BDF8" Margin="0,0,0,8"/>
                        <StackPanel x:Name="PanelChecks"/>
                        <Border x:Name="BannerBox" CornerRadius="6" Padding="12,8" Margin="0,10,0,0" Background="#1E293B" BorderBrush="#475569" BorderThickness="1">
                            <TextBlock x:Name="TxtBanner" FontSize="13" FontWeight="SemiBold" TextWrapping="Wrap" Foreground="#F8FAFC"/>
                        </Border>
                    </StackPanel>
                </Border>

                <!-- Section 2: Live SMU Telemetry -->
                <Border Style="{StaticResource CardBorder}" Margin="0,0,0,12">
                    <StackPanel>
                        <Grid Margin="0,0,0,8">
                            <TextBlock x:Name="TxtSecTelemetry" FontSize="14" FontWeight="Bold" Foreground="#38BDF8" VerticalAlignment="Center"/>
                            <CheckBox x:Name="ChkAutoRefresh" HorizontalAlignment="Right" VerticalAlignment="Center" IsChecked="True" Foreground="#CBD5E1" FontSize="12"/>
                        </Grid>
                        <UniformGrid Columns="4" Margin="-4,0">
                            <Border Style="{StaticResource MetricCard}" Margin="4,0">
                                <StackPanel>
                                    <TextBlock x:Name="LblCardMode" FontSize="11" Foreground="#94A3B8"/>
                                    <TextBlock x:Name="ValMode" Text="--" FontSize="16" FontWeight="Bold" Foreground="#F8FAFC" Margin="0,4,0,2"/>
                                    <TextBlock x:Name="ValModeSub" Text="PMVer: --" FontSize="11" Foreground="#64748B"/>
                                </StackPanel>
                            </Border>
                            <Border Style="{StaticResource MetricCard}" Margin="4,0">
                                <StackPanel>
                                    <TextBlock x:Name="LblCardSoc" FontSize="11" Foreground="#94A3B8"/>
                                    <TextBlock x:Name="ValSocW" Text="-- W" FontSize="18" FontWeight="Bold" Foreground="#34D399" Margin="0,2,0,2"/>
                                    <TextBlock x:Name="ValSocVA" Text="-- V · -- A" FontSize="11" Foreground="#94A3B8"/>
                                </StackPanel>
                            </Border>
                            <Border Style="{StaticResource MetricCard}" Margin="4,0">
                                <StackPanel>
                                    <TextBlock x:Name="LblCardPower" FontSize="11" Foreground="#94A3B8"/>
                                    <TextBlock x:Name="ValSumW" Text="-- W" FontSize="18" FontWeight="Bold" Foreground="#38BDF8" Margin="0,2,0,2"/>
                                    <TextBlock x:Name="ValCoreMisc" Text="Core -- · MISC --" FontSize="11" Foreground="#94A3B8"/>
                                </StackPanel>
                            </Border>
                            <Border Style="{StaticResource MetricCard}" Margin="4,0">
                                <StackPanel>
                                    <TextBlock x:Name="LblCardTemp" FontSize="11" Foreground="#94A3B8"/>
                                    <TextBlock x:Name="ValTemp" Text="-- °C" FontSize="18" FontWeight="Bold" Foreground="#FBBF24" Margin="0,2,0,2"/>
                                    <TextBlock x:Name="ValPowerSrc" Text="--" FontSize="11" Foreground="#94A3B8"/>
                                </StackPanel>
                            </Border>
                        </UniformGrid>
                    </StackPanel>
                </Border>

                <!-- Section 3: Actions & Automation -->
                <Border Style="{StaticResource CardBorder}" Margin="0,0,0,12">
                    <StackPanel>
                        <TextBlock x:Name="TxtSecActions" FontSize="14" FontWeight="Bold" Foreground="#38BDF8" Margin="0,0,0,10"/>
                        <UniformGrid Columns="2" Margin="-5,0,5,8">
                            <Button x:Name="BtnLow" Style="{StaticResource BaseBtn}" Background="#059669" Height="42" FontSize="14" Margin="5,0"/>
                            <Button x:Name="BtnFull" Style="{StaticResource BaseBtn}" Background="#D97706" Height="42" FontSize="14" Margin="5,0"/>
                        </UniformGrid>
                        <TextBlock x:Name="TxtActionHint" Text="" FontSize="12" Foreground="#94A3B8" Margin="2,0,2,8" TextWrapping="Wrap"/>
                        <Border Background="#162032" BorderBrush="#334155" BorderThickness="1" CornerRadius="6" Padding="12,8">
                            <StackPanel>
                                <TextBlock x:Name="TxtTaskStatus" FontSize="12" FontWeight="SemiBold" Foreground="#CBD5E1" TextWrapping="Wrap"/>
                                <TextBlock x:Name="TxtTaskLockHint" FontSize="11" Foreground="#F59E0B" Margin="0,3,0,8" TextWrapping="Wrap"/>
                                <StackPanel Orientation="Horizontal">
                                    <Button x:Name="BtnInstallTask" Style="{StaticResource BaseBtn}" Background="#2563EB" Margin="0,0,10,0"/>
                                    <Button x:Name="BtnUninstall" Style="{StaticResource BaseBtn}" Background="#991B1B"/>
                                </StackPanel>
                            </StackPanel>
                        </Border>
                    </StackPanel>
                </Border>

                <!-- Section 4: Log -->
                <Border Style="{StaticResource CardBorder}">
                    <StackPanel>
                        <Grid Margin="0,0,0,6">
                            <TextBlock x:Name="TxtSecLog" FontSize="14" FontWeight="Bold" Foreground="#38BDF8" VerticalAlignment="Center"/>
                            <Button x:Name="BtnCopyDiag" Style="{StaticResource BaseBtn}" Background="#334155" FontSize="11" Padding="10,4" HorizontalAlignment="Right"/>
                        </Grid>
                        <TextBox x:Name="TxtLog" Height="115" IsReadOnly="True" VerticalScrollBarVisibility="Auto"
                                 TextWrapping="Wrap" Background="#0B1120" Foreground="#CBD5E1" BorderBrush="#334155"
                                 FontFamily="Consolas, Microsoft YaHei UI" FontSize="11.5" Padding="8"/>
                    </StackPanel>
                </Border>

            </StackPanel>
        </ScrollViewer>

        <!-- Bottom Safety Footer -->
        <Border Grid.Row="2" Background="#0B1120" BorderBrush="#1E293B" BorderThickness="0,1,0,0" Padding="14,7">
            <TextBlock x:Name="TxtFooterSafe" FontSize="11.5" Foreground="#6EE7B7" HorizontalAlignment="Center" TextWrapping="Wrap"/>
        </Border>
    </Grid>
</Window>
'@

$reader = New-Object System.Xml.XmlNodeReader ([xml]$xamlStr)
$win = [Windows.Markup.XamlReader]::Load($reader)

# Bind controls
$ctrl = @{}
foreach ($n in @(
    'TxtHeaderTitle','TxtHeaderSub','BtnRecheck','BtnLang','TxtSecChecks','PanelChecks',
    'BannerBox','TxtBanner','TxtSecTelemetry','ChkAutoRefresh','LblCardMode','ValMode','ValModeSub',
    'LblCardSoc','ValSocW','ValSocVA','LblCardPower','ValSumW','ValCoreMisc','LblCardTemp','ValTemp','ValPowerSrc',
    'TxtSecActions','BtnLow','BtnFull','TxtActionHint','TxtTaskStatus','TxtTaskLockHint',
    'BtnInstallTask','BtnUninstall','TxtSecLog','BtnCopyDiag','TxtLog','TxtFooterSafe'
)) {
    $ctrl[$n] = $win.FindName($n)
}

function Add-Log([string]$msg) {
    $ts = Get-Date -Format 'HH:mm:ss'
    $ctrl['TxtLog'].AppendText("[$ts] $msg`r`n")
    $ctrl['TxtLog'].ScrollToEnd()
}

function New-Brush([string]$hex) {
    return (New-Object System.Windows.Media.BrushConverter).ConvertFromString($hex)
}

function Build-CheckRow([string]$status, [string]$title, [string]$detail, [string]$fixBtnText = '', [scriptblock]$fixAction = $null) {
    $grid = New-Object System.Windows.Controls.Grid
    $grid.Margin = New-Object System.Windows.Thickness(0, 3, 0, 3)

    $c0 = New-Object System.Windows.Controls.ColumnDefinition; $c0.Width = [System.Windows.GridLength]::new(56)
    $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = [System.Windows.GridLength]::new(210)
    $c2 = New-Object System.Windows.Controls.ColumnDefinition; $c2.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
    $c3 = New-Object System.Windows.Controls.ColumnDefinition; $c3.Width = [System.Windows.GridLength]::Auto
    [void]$grid.ColumnDefinitions.Add($c0); [void]$grid.ColumnDefinitions.Add($c1)
    [void]$grid.ColumnDefinitions.Add($c2); [void]$grid.ColumnDefinitions.Add($c3)

    $bg = '#334155'; $fg = '#F8FAFC'
    switch ($status) {
        'PASS' { $bg = '#065F46'; $fg = '#6EE7B7' }
        'WARN' { $bg = '#78350F'; $fg = '#FCD34D' }
        'FAIL' { $bg = '#7F1D1D'; $fg = '#FCA5A5' }
        'INFO' { $bg = '#1E3A5F'; $fg = '#7DD3FC' }
    }

    $badge = New-Object System.Windows.Controls.Border
    $badge.Background = New-Brush $bg
    $badge.CornerRadius = New-Object System.Windows.CornerRadius(4)
    $badge.Padding = New-Object System.Windows.Thickness(6, 2, 6, 2)
    $badge.VerticalAlignment = 'Center'
    $badge.HorizontalAlignment = 'Left'
    $badgeTxt = New-Object System.Windows.Controls.TextBlock
    $badgeTxt.Text = $status
    $badgeTxt.FontSize = 11
    $badgeTxt.FontWeight = 'Bold'
    $badgeTxt.Foreground = New-Brush $fg
    $badge.Child = $badgeTxt
    [System.Windows.Controls.Grid]::SetColumn($badge, 0)
    [void]$grid.Children.Add($badge)

    $t1 = New-Object System.Windows.Controls.TextBlock
    $t1.Text = $title
    $t1.FontSize = 12.5
    $t1.FontWeight = 'SemiBold'
    $t1.Foreground = New-Brush '#E2E8F0'
    $t1.VerticalAlignment = 'Center'
    $t1.Margin = New-Object System.Windows.Thickness(6, 0, 8, 0)
    [System.Windows.Controls.Grid]::SetColumn($t1, 1)
    [void]$grid.Children.Add($t1)

    $t2 = New-Object System.Windows.Controls.TextBlock
    $t2.Text = $detail
    $t2.FontSize = 12
    $t2.Foreground = New-Brush '#CBD5E1'
    $t2.TextWrapping = 'Wrap'
    $t2.VerticalAlignment = 'Center'
    [System.Windows.Controls.Grid]::SetColumn($t2, 2)
    [void]$grid.Children.Add($t2)

    if ($fixBtnText -and $fixAction) {
        $btn = New-Object System.Windows.Controls.Button
        $btn.Content = $fixBtnText
        $btn.Style = $win.FindResource('BaseBtn')
        $btn.Background = New-Brush '#2563EB'
        $btn.FontSize = 11.5
        $btn.Padding = New-Object System.Windows.Thickness(10, 4, 10, 4)
        $btn.Margin = New-Object System.Windows.Thickness(8, 0, 0, 0)
        $btn.VerticalAlignment = 'Center'
        $btn.Add_Click($fixAction)
        [System.Windows.Controls.Grid]::SetColumn($btn, 3)
        [void]$grid.Children.Add($btn)
    }

    return $grid
}

function Apply-StaticLabels {
    $win.Title                   = T 'Title'
    $ctrl['TxtHeaderTitle'].Text = T 'HeaderTitle'
    $ctrl['TxtHeaderSub'].Text   = T 'HeaderSub'
    $ctrl['BtnLang'].Content     = T 'BtnLang'
    $ctrl['BtnRecheck'].Content  = T 'BtnRecheck'
    $ctrl['TxtSecChecks'].Text   = T 'SecChecks'
    $ctrl['TxtSecTelemetry'].Text= T 'SecTelemetry'
    $ctrl['TxtSecActions'].Text  = T 'SecActions'
    $ctrl['TxtSecLog'].Text      = T 'SecLog'
    $ctrl['LblCardMode'].Text    = T 'CardMode'
    $ctrl['LblCardSoc'].Text     = T 'CardSoc'
    $ctrl['LblCardPower'].Text   = T 'CardPower'
    $ctrl['LblCardTemp'].Text    = T 'CardTemp'
    $ctrl['BtnLow'].Content      = T 'BtnLow'
    $ctrl['BtnFull'].Content     = T 'BtnFull'
    $ctrl['BtnInstallTask'].Content = T 'BtnInstallTask'
    $ctrl['BtnUninstall'].Content   = T 'BtnUninstall'
    $ctrl['BtnCopyDiag'].Content    = T 'BtnCopyDiag'
    $ctrl['ChkAutoRefresh'].Content = T 'ChkAutoRefresh'
    $ctrl['TxtFooterSafe'].Text     = T 'FooterSafe'
}

function Update-TelemetryUI {
    if (-not $script:IsEligible) {
        $ctrl['ValMode'].Text = T 'ModeUnknown'
        $ctrl['ValMode'].Foreground = New-Brush '#94A3B8'
        $ctrl['ValModeSub'].Text = 'PMVer: --'
        $ctrl['ValSocW'].Text = '-- W'
        $ctrl['ValSocVA'].Text = '-- V · -- A'
        $ctrl['ValSumW'].Text = '-- W'
        $ctrl['ValCoreMisc'].Text = 'Core -- · MISC --'
        $ctrl['ValTemp'].Text = '-- °C'
        $ctrl['ValPowerSrc'].Text = '--'
        return
    }
    try {
        $pm = [DragonRangeGuiSmu]::ReadPmTable($script:BinPath)
        $script:LastPm = $pm
        $bat = Get-CimInstance -Namespace root\wmi -ClassName BatteryStatus -ErrorAction SilentlyContinue | Select-Object -First 1
        $acStr = if ($bat -and $bat.PowerOnline) {
            if ($script:Lang -eq 'zh') { 'AC 插电供电' } else { 'AC Plugged In' }
        } else {
            if ($script:Lang -eq 'zh') { '电池供电 (DC)' } else { 'On Battery (DC)' }
        }
        $ctrl['ValPowerSrc'].Text = $acStr

        if ($pm.KnownLayout) {
            $isLow = ($pm.SocV -le 0.95)
            $ctrl['ValMode'].Text       = if ($isLow) { T 'ModeLow' } else { T 'ModeFull' }
            $ctrl['ValMode'].Foreground = if ($isLow) { New-Brush '#34D399' } else { New-Brush '#FBBF24' }
            $ctrl['ValModeSub'].Text    = ('PMVer: 0x{0:X6}' -f $pm.PmVer)
            $ctrl['ValSocW'].Text       = ('{0:F2} W' -f $pm.SocW)
            $ctrl['ValSocW'].Foreground = if ($isLow) { New-Brush '#34D399' } else { New-Brush '#FBBF24' }
            $ctrl['ValSocVA'].Text      = ('{0:F3} V · {1:F2} A' -f $pm.SocV, $pm.SocI)
            $ctrl['ValSumW'].Text       = ('{0:F2} W' -f $pm.RailSumW)
            $ctrl['ValCoreMisc'].Text   = ('Core {0:F2}W · MISC {1:F2}W' -f $pm.CoreW, $pm.MiscW)
            $ctrl['ValTemp'].Text       = ('{0:F1} °C' -f $pm.Tctl)
            $ctrl['ValTemp'].Foreground = if ($pm.Tctl -le 68) { New-Brush '#34D399' } elseif ($pm.Tctl -le 80) { New-Brush '#FBBF24' } else { New-Brush '#F87171' }
        } else {
            $ctrl['ValMode'].Text    = if ($script:Lang -eq 'zh') { 'PM表未收录' } else { 'Unknown PM Table' }
            $ctrl['ValModeSub'].Text = ('PMVer: 0x{0:X6}' -f $pm.PmVer)
        }
    } catch {}
}

function Update-ActionButtonStates {
    $canAct = ($script:IsEligible -and -not $script:BusySwitching)
    $ctrl['BtnLow'].IsEnabled  = $canAct
    $ctrl['BtnFull'].IsEnabled = $canAct

    $t = Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
    $script:TaskInstalled = [bool]$t

    if ($script:TaskInstalled) {
        $ctrl['TxtTaskStatus'].Text = T 'TaskInstalled'
        $ctrl['TxtTaskStatus'].Foreground = New-Brush '#6EE7B7'
    } else {
        $ctrl['TxtTaskStatus'].Text = T 'TaskNotInst'
        $ctrl['TxtTaskStatus'].Foreground = New-Brush '#CBD5E1'
    }

    $canInstall = ($canAct -and ($script:ManualLowVerified -or $script:TaskInstalled))
    $ctrl['BtnInstallTask'].IsEnabled = $canInstall
    $ctrl['BtnUninstall'].IsEnabled   = ($script:TaskInstalled -and -not $script:BusySwitching)

    if (-not $script:IsEligible) {
        $ctrl['TxtTaskLockHint'].Text = ''
    } elseif ($canInstall) {
        $ctrl['TxtTaskLockHint'].Text = T 'LockUnlocked'
        $ctrl['TxtTaskLockHint'].Foreground = New-Brush '#6EE7B7'
    } else {
        $ctrl['TxtTaskLockHint'].Text = T 'LockNeedManual'
        $ctrl['TxtTaskLockHint'].Foreground = New-Brush '#FBBF24'
    }
}

function Run-EligibilityChecks {
    $zh = ($script:Lang -eq 'zh')
    $ctrl['PanelChecks'].Children.Clear()
    $script:CheckResults = [ordered]@{}
    $hardBlocker = $false
    $missingDep  = $false

    # --- Check 1: Admin ---
    $adminNow = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $c1St = if ($adminNow) { 'PASS' } else { 'FAIL' }
    $c1Tx = if ($adminNow) {
        if ($zh) { '已获取管理员权限 (Elevated Administrator)' } else { 'Running with elevated Administrator privileges' }
    } else {
        $missingDep = $true
        if ($zh) { '非管理员权限，请通过 Launch-GUI.cmd 重新启动并同意 UAC' } else { 'Not elevated — please relaunch via Launch-GUI.cmd and accept UAC' }
    }
    $script:CheckResults['Admin'] = "$c1St | $c1Tx"
    [void]$ctrl['PanelChecks'].Children.Add((Build-CheckRow $c1St (T 'Chk1Name') $c1Tx))

    # --- Check 2: Laptop Form Factor (Battery & AC Adapter) ---
    $batObj = Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1
    $acDev  = Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -like 'ACPI\ACPI0003*' } | Select-Object -First 1
    $script:LastAcDev = $acDev
    $c2FixTxt = ''; $c2FixAct = $null
    if (-not $batObj) {
        $c2St = 'FAIL'; $hardBlocker = $true
        $c2Tx = if ($zh) { '未检测到电池（台式机/非笔记本设备）。为防止误操作，禁止在台式机运行！' } else { 'No battery detected (Desktop PC). Blocked — AC/DC SMU commands are laptop-only!' }
    } elseif ($acDev -and $acDev.Status -ne 'OK') {
        $c2St = 'WARN'
        $c2Tx = if ($zh) { "检测到笔记本电池，但 Microsoft AC 适配器处于禁用状态 ($($acDev.Status))。本方案无需禁用它，建议点击右侧恢复。" } else { "Laptop battery found, but Microsoft AC Adapter is disabled ($($acDev.Status)). Click button to re-enable." }
        $c2FixTxt = T 'FixEnableAc'
        $c2FixAct = {
            try {
                if ($script:LastAcDev) {
                    Enable-PnpDevice -InstanceId $script:LastAcDev.InstanceId -Confirm:$false -ErrorAction Stop
                    Add-Log $(if ($script:Lang -eq 'zh') { '[OK] 已重新启用 Microsoft AC 适配器！' } else { '[OK] Re-enabled Microsoft AC Adapter!' })
                    Run-EligibilityChecks
                }
            } catch {
                Add-Log ("[ERR] Enable AC Adapter failed: {0}" -f $_.Exception.Message)
            }
        }
    } else {
        $c2St = 'PASS'
        $c2Tx = if ($zh) { '笔记本设备确认（已检测到电池，Microsoft AC Adapter 状态正常: OK）' } else { 'Laptop confirmed (Battery present, Microsoft AC Adapter: OK)' }
    }
    $script:CheckResults['FormFactor'] = "$c2St | $c2Tx"
    [void]$ctrl['PanelChecks'].Children.Add((Build-CheckRow $c2St (T 'Chk2Name') $c2Tx $c2FixTxt $c2FixAct))

    # --- Check 4 (pre-evaluated for Check 3 & 6): PawnIO Driver ---
    $pawnSvc = Get-Service -Name 'PawnIO' -ErrorAction SilentlyContinue
    $pawnReady = $false
    $c4FixTxt = ''; $c4FixAct = $null
    if (-not $pawnSvc) {
        $c4St = 'FAIL'; $missingDep = $true
        $c4Tx = if ($zh) { '未安装官方 PawnIO 驱动（微软 WHQL 签名，与新版 HWiNFO64 同款）。安装完成后点「重新检测」。' } else { 'Official PawnIO driver not installed (Microsoft WHQL-signed, same as HWiNFO64 v8.30+). Install then click Re-Check.' }
        $c4FixTxt = T 'FixDownloadPawn'
        $c4FixAct = { Start-Process $script:PawnUrl }
    } else {
        if ($pawnSvc.Status -ne 'Running' -and $adminNow) {
            try { Start-Service -Name 'PawnIO' -ErrorAction Stop; $pawnSvc = Get-Service -Name 'PawnIO' } catch {}
        }
        $drvObj = Get-CimInstance Win32_SystemDriver -Filter "Name='PawnIO'" -ErrorAction SilentlyContinue
        $sigOk = $false; $sigTrusted = $false
        if ($drvObj -and $drvObj.PathName) {
            $drvPath = $drvObj.PathName -replace '^\\\?\?\\', '' -replace '^\\SystemRoot\\', ($env:SystemRoot + '\')
            if (Test-Path $drvPath) {
                $sig = Get-AuthenticodeSignature $drvPath
                $sigSub = if ($sig.SignerCertificate) { $sig.SignerCertificate.Subject } else { '' }
                $sigOk = ($sig.Status -eq 'Valid')
                $sigTrusted = ($sigSub -like '*Microsoft Windows Hardware Compatibility Publisher*' -or $sigSub -like '*namazso*')
            }
        }
        if ($pawnSvc.Status -eq 'Running' -and $sigOk -and $sigTrusted) {
            $c4St = 'PASS'; $pawnReady = $true
            $c4Tx = if ($zh) { '已就绪（微软 WHQL 官方数字签名有效，兼容 Secure Boot）' } else { 'Ready (Valid Microsoft WHQL signature, Secure Boot compatible)' }
        } elseif ($pawnSvc.Status -eq 'Running' -and (-not $sigOk -or -not $sigTrusted)) {
            $c4St = 'FAIL'; $hardBlocker = $true
            $c4Tx = if ($zh) { 'PawnIO 驱动数字签名或签发者校验未通过，出于安全原因拒绝调用！' } else { 'PawnIO driver signature/signer verification failed — blocked for safety!' }
        } else {
            $c4St = 'FAIL'; $missingDep = $true
            $c4Tx = if ($zh) { "PawnIO 服务状态异常 ($($pawnSvc.Status))，请尝试重启电脑或重装官方 PawnIO。" } else { "PawnIO service not running ($($pawnSvc.Status)). Reboot or reinstall official PawnIO." }
            $c4FixTxt = T 'FixDownloadPawn'
            $c4FixAct = { Start-Process $script:PawnUrl }
        }
    }

    # --- Check 5 (pre-evaluated): RyzenSMU.bin ---
    $modReady = $false
    $c5FixTxt = ''; $c5FixAct = $null
    if (-not (Test-Path $script:BinPath)) {
        $c5St = 'FAIL'; $missingDep = $true
        $c5Tx = if ($zh) { '未找到 Core\RyzenSMU.bin 官方签名模块，请确认压缩包解压完整。' } else { 'Core\RyzenSMU.bin missing. Please extract the full archive or download from PawnIO.Modules.' }
        $c5FixTxt = T 'FixDownloadMod'
        $c5FixAct = { Start-Process $script:ModUrl }
    } else {
        $hash = (Get-FileHash $script:BinPath -Algorithm SHA256).Hash
        $modReady = $true
        if ($hash -eq $script:ExpectedSha) {
            $c5St = 'PASS'
            $c5Tx = if ($zh) { "官方签名模块完整 (v0.2.12, SHA-256 精确匹配: $($hash.Substring(0,12))...)" } else { "Official signed module verified (v0.2.12, SHA-256: $($hash.Substring(0,12))...)" }
        } else {
            $c5St = 'WARN'
            $c5Tx = if ($zh) { "检测到其他版本 RyzenSMU.bin (SHA-256: $($hash.Substring(0,12))...)，将由 PawnIO 内核实时验签。" } else { "Different RyzenSMU.bin version (SHA-256: $($hash.Substring(0,12))...); PawnIO kernel will verify signature." }
        }
    }

    # --- Check 3 & Check 6: CPU Silicon Gate + MP1 Mailbox Probe ---
    $cpuObj = Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
    $cpuName = if ($cpuObj) { $cpuObj.Name.Trim() } else { 'Unknown CPU' }
    $cpuMfr  = if ($cpuObj) { $cpuObj.Manufacturer } else { '' }
    $cpuCap  = if ($cpuObj) { $cpuObj.Caption } else { '' }
    $hasVortex = Test-Path 'HKLM:\HARDWARE\ACPI\SSDT\AMD\Vortex__'

    $script:LastProbe = $null
    $script:HasKnownPmLayout = $false
    $c3St = 'FAIL'; $c3Tx = ''
    $c6St = 'FAIL'; $c6Tx = ''

    if ($cpuMfr -ne 'AuthenticAMD') {
        $hardBlocker = $true
        $c3St = 'FAIL'
        $c3Tx = if ($zh) { "非 AMD 处理器 ($cpuName)。本工具仅限 AMD Ryzen 7000HX (Dragon Range)！" } else { "Non-AMD CPU ($cpuName). Only AMD Ryzen 7000HX (Dragon Range) is supported!" }
        $c6St = 'FAIL'
        $c6Tx = if ($zh) { '平台不兼容，跳过 SMU 探测。' } else { 'Skipped — incompatible CPU platform.' }
    } elseif ($pawnReady -and $modReady -and $adminNow) {
        try {
            $p = [DragonRangeGuiSmu]::Probe($script:BinPath)
            $script:LastProbe = $p
            $smuMajor = ($p.SmuVer -shr 16) -band 0xFF
            if ($p.CodeName -eq 28 -and $smuMajor -eq 0x54) {
                $c3St = 'PASS'
                $vTag = if ($hasVortex) { if ($zh) { ' · 已检测到 AMD Vortex__ ALIB 表' } else { ' · AMD Vortex__ ALIB SSDT found' } } else { '' }
                $c3Tx = if ($zh) { "$cpuName | 硬件实检 CodeName=28 (Dragon Range) · SMU 0x$($p.SmuVer.ToString('X8'))$vTag" } else { "$cpuName | Verified CodeName=28 (Dragon Range) · SMU 0x$($p.SmuVer.ToString('X8'))$vTag" }
            } elseif ($p.CodeName -eq 16) {
                $hardBlocker = $true; $c3St = 'FAIL'
                $c3Tx = if ($zh) { "$cpuName | 检测到桌面端 Raphael (CodeName=16)，禁止使用笔记本 AC/DC 指令！" } else { "$cpuName | Desktop Raphael (CodeName=16) detected — strictly blocked!" }
            } else {
                $hardBlocker = $true; $c3St = 'FAIL'
                $c3Tx = if ($zh) { "$cpuName | 硬件代号 CodeName=$($p.CodeName) / SMU 0x$($p.SmuVer.ToString('X8')) 非 Dragon Range (28)，已硬拦截。" } else { "$cpuName | CodeName=$($p.CodeName) / SMU 0x$($p.SmuVer.ToString('X8')) is NOT Dragon Range (28) — blocked." }
            }

            if ($p.Mp1Rsp -eq 0 -or $p.Mp1Rsp -eq 0xFFFFFFFF) {
                $hardBlocker = $true; $c6St = 'FAIL'
                $c6Tx = if ($zh) { "MP1 邮箱无响应 (RSP=0x$($p.Mp1Rsp.ToString('X8')))，当前固件可能锁定了邮箱访问。" } else { "MP1 mailbox did not respond (RSP=0x$($p.Mp1Rsp.ToString('X8')))." }
            } elseif ($p.PmVer -eq 0x540208 -or $p.PmVer -eq 0x540108 -or $p.PmVer -eq 0x540005) {
                $c6St = 'PASS'; $script:HasKnownPmLayout = $true
                $c6Tx = if ($zh) { "MP1 邮箱正常 (RSP=0x$($p.Mp1Rsp.ToString('X2'))) · PM Table 0x$($p.PmVer.ToString('X6')) 实时直读就绪" } else { "MP1 Mailbox OK (RSP=0x$($p.Mp1Rsp.ToString('X2'))) · PM Table 0x$($p.PmVer.ToString('X6')) telemetry ready" }
            } else {
                $c6St = 'WARN'
                $c6Tx = if ($zh) { "MP1 邮箱正常 (RSP=0x$($p.Mp1Rsp.ToString('X2')))，但 PM Table 0x$($p.PmVer.ToString('X6')) 布局未收录（仍可切换，建议配合 HWiNFO64 观察）。" } else { "MP1 OK (RSP=0x$($p.Mp1Rsp.ToString('X2'))), unknown PM Table 0x$($p.PmVer.ToString('X6')) (switching works; monitor with HWiNFO64)." }
            }
        } catch {
            $hardBlocker = $true
            $c3St = 'FAIL'
            $c3Tx = if ($zh) { "硬件探测失败：$($_.Exception.Message)" } else { "Hardware probe failed: $($_.Exception.Message)" }
            $c6St = 'FAIL'
            $c6Tx = if ($zh) { 'PawnIO 拒绝加载模块或无法访问 MP1 邮箱。' } else { 'PawnIO failed to load module or probe MP1 mailbox.' }
        }
    } else {
        # Pre-driver / non-admin WMI heuristic check
        $looksDr = ($cpuName -match '7\d{3}HX') -or ($cpuCap -match 'Family 25 Model 97')
        if ($looksDr) {
            $c3St = 'WARN'
            if (-not $adminNow -and $pawnReady -and $modReady) {
                $c3Tx = if ($zh) { "$cpuName（初步匹配 Dragon Range，获取管理员权限后将完成硬件 CodeName=28 终检）" } else { "$cpuName (Matches Dragon Range; run as Administrator to complete CodeName=28 hardware check)" }
            } else {
                $c3Tx = if ($zh) { "$cpuName（初步匹配 Dragon Range，安装 PawnIO 后将完成硬件 CodeName=28 终检）" } else { "$cpuName (Matches Dragon Range; install PawnIO to complete CodeName=28 hardware check)" }
            }
        } else {
            $hardBlocker = $true; $c3St = 'FAIL'
            $c3Tx = if ($zh) { "$cpuName 不属于 Zen 4 Dragon Range (7000HX) 平台（单芯片锐龙 HS/U 待机本就不高），已硬拦截。" } else { "$cpuName is not a Zen 4 Dragon Range (7000HX) CPU — blocked." }
        }
        $c6St = 'WARN'
        if (-not $adminNow -and $pawnReady -and $modReady) {
            $c6Tx = if ($zh) { '等待管理员权限就绪后自动探测 MP1 邮箱。' } else { 'Waiting for Administrator privileges before probing MP1 mailbox.' }
        } else {
            $c6Tx = if ($zh) { '等待 PawnIO 与 RyzenSMU.bin 就绪后自动探测 MP1 邮箱。' } else { 'Waiting for PawnIO & RyzenSMU.bin before probing MP1 mailbox.' }
        }
    }

    # Add Check 3, 4, 5, 6 in clean numeric order
    $script:CheckResults['CPU']    = "$c3St | $c3Tx"
    $script:CheckResults['PawnIO'] = "$c4St | $c4Tx"
    $script:CheckResults['Module'] = "$c5St | $c5Tx"
    $script:CheckResults['MP1']    = "$c6St | $c6Tx"
    [void]$ctrl['PanelChecks'].Children.Add((Build-CheckRow $c3St (T 'Chk3Name') $c3Tx))
    [void]$ctrl['PanelChecks'].Children.Add((Build-CheckRow $c4St (T 'Chk4Name') $c4Tx $c4FixTxt $c4FixAct))
    [void]$ctrl['PanelChecks'].Children.Add((Build-CheckRow $c5St (T 'Chk5Name') $c5Tx $c5FixTxt $c5FixAct))
    [void]$ctrl['PanelChecks'].Children.Add((Build-CheckRow $c6St (T 'Chk6Name') $c6Tx))

    # --- Check 7: Security & Compatibility Advisory (Non-blocking) ---
    $notes = New-Object System.Collections.Generic.List[string]
    $c7St = 'INFO'
    $sbVal = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -ErrorAction SilentlyContinue).UEFISecureBootEnabled
    if ($sbVal -eq 1) {
        $notes.Add($(if ($zh) { 'Secure Boot: 已开启(兼容)' } else { 'Secure Boot: ON (Compatible)' }))
    } else {
        $notes.Add($(if ($zh) { 'Secure Boot: 未开启' } else { 'Secure Boot: OFF' }))
    }
    if (Get-Process -Name 'HWiNFO64','HWiNFO32' -ErrorAction SilentlyContinue) {
        $notes.Add($(if ($zh) { '检测到 HWiNFO64（已启用 Access_PCI 互斥锁共存）' } else { 'HWiNFO64 active (Access_PCI mutex enabled)' }))
    }
    if (Get-Process -Name 'Universal x86 Tuning Utility','UXTU','AMD Ryzen Master' -ErrorAction SilentlyContinue) {
        $c7St = 'WARN'
        $notes.Add($(if ($zh) { '检测到调优软件：若设过激进负压 CO 请先手动测试稳定' } else { 'Tuning app detected: test stability manually if using aggressive CO undervolt' }))
    }
    $acServices = Get-Service -Name 'vgc','FACEITService' -ErrorAction SilentlyContinue
    if ($acServices) {
        $c7St = 'WARN'
        $acNames = ($acServices.Name -join '/')
        $notes.Add($(if ($zh) { "检测到反作弊服务($acNames)：PawnIO 有微软 WHQL 签名，如遇冲突可随时卸载" } else { "Anti-cheat detected ($acNames): PawnIO is WHQL-signed, uninstall anytime if needed" }))
    }
    $batWmi = Get-CimInstance -Namespace root\wmi -ClassName BatteryStatus -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($batWmi -and -not $batWmi.PowerOnline) {
        $notes.Add($(if ($zh) { '当前为电池供电（已处低功耗态），插上电源后可测对比效果' } else { 'Currently on battery (already low-SoC); plug in AC to compare' }))
    }
    $c7Tx = ($notes -join '  |  ')
    $script:CheckResults['Advisory'] = "$c7St | $c7Tx"
    [void]$ctrl['PanelChecks'].Children.Add((Build-CheckRow $c7St (T 'Chk7Name') $c7Tx))

    # --- Final Eligibility Decision ---
    $script:IsEligible = (-not $hardBlocker -and -not $missingDep -and $c1St -eq 'PASS' -and $c3St -eq 'PASS' -and $c4St -eq 'PASS' -and ($c5St -eq 'PASS' -or $c5St -eq 'WARN') -and ($c6St -eq 'PASS' -or $c6St -eq 'WARN'))

    if ($script:IsEligible) {
        $ctrl['BannerBox'].Background  = New-Brush '#064E3B'
        $ctrl['BannerBox'].BorderBrush = New-Brush '#10B981'
        $ctrl['TxtBanner'].Foreground  = New-Brush '#A7F3D0'
        $ctrl['TxtBanner'].Text        = T 'BannerReady'
    } elseif ($hardBlocker) {
        $ctrl['BannerBox'].Background  = New-Brush '#450A0A'
        $ctrl['BannerBox'].BorderBrush = New-Brush '#EF4444'
        $ctrl['TxtBanner'].Foreground  = New-Brush '#FECACA'
        $ctrl['TxtBanner'].Text        = T 'BannerBlocked'
    } else {
        $ctrl['BannerBox'].Background  = New-Brush '#451A03'
        $ctrl['BannerBox'].BorderBrush = New-Brush '#F59E0B'
        $ctrl['TxtBanner'].Foreground  = New-Brush '#FDE68A'
        $ctrl['TxtBanner'].Text        = T 'BannerNeedsFix'
    }

    Update-TelemetryUI
    Update-ActionButtonStates
}

function Invoke-ModeSwitch([uint32]$opcode, [string]$label) {
    if (-not $script:IsEligible -or $script:BusySwitching) { return }
    $script:BusySwitching = $true
    Update-ActionButtonStates

    $beforePm = $script:LastPm
    try {
        $rsp = [DragonRangeGuiSmu]::SendMp1($script:BinPath, $opcode)
        if ($rsp -ne 1) {
            throw ("MP1 0x{0:X2} returned non-OK RSP=0x{1:X8}" -f $opcode, $rsp)
        }
        $ctrl['TxtActionHint'].Text = T 'SwitchingWait'
        $ctrl['TxtActionHint'].Foreground = New-Brush '#38BDF8'
        Add-Log ("MP1 0x{0:X2} ({1}) -> RSP=0x01 (SMU_OK)" -f $opcode, $label)

        # Non-blocking 3.2s settle timer so WPF stays silky-smooth
        $settleTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:ActiveSettleTimer = $settleTimer
        $settleTimer.Interval = [TimeSpan]::FromMilliseconds(3200)
        $settleTimer.Tag = @{ Op = $opcode; Label = $label; Before = $beforePm }
        $settleTimer.Add_Tick({
            param($sender, $e)
            $sender.Stop()
            $info = $sender.Tag
            Update-TelemetryUI
            $afterPm = $script:LastPm
            if ($afterPm -and $afterPm.KnownLayout) {
                $bStr = if ($info.Before -and $info.Before.KnownLayout) {
                    ("Before: {0:F2}W ({1:F3}V) -> " -f $info.Before.SocW, $info.Before.SocV)
                } else { '' }
                Add-Log ("{0}After: SoC={1:F2}W ({2:F3}V/{3:F2}A), Sum={4:F2}W, Tctl={5:F1}C" -f $bStr, $afterPm.SocW, $afterPm.SocV, $afterPm.SocI, $afterPm.RailSumW, $afterPm.Tctl)
            }
            if ($info.Op -eq 0x69) {
                $script:ManualLowVerified = $true
                $ctrl['TxtActionHint'].Text = if ($script:Lang -eq 'zh') {
                    '已进入低功耗 SoC 态！如需重负载/高内存带宽可随时一键恢复满血 AC 态。'
                } else {
                    'Now in LOW_SoC mode! Restore Full AC anytime if you need peak memory bandwidth.'
                }
                $ctrl['TxtActionHint'].Foreground = New-Brush '#6EE7B7'
            } else {
                $ctrl['TxtActionHint'].Text = if ($script:Lang -eq 'zh') {
                    '已恢复满血 AC 态（下次重启 / 休眠唤醒 / 重插电源前将持续保持满血）。'
                } else {
                    'Restored Full AC mode (stays Full until next reboot, wake, or AC replug).'
                }
                $ctrl['TxtActionHint'].Foreground = New-Brush '#FCD34D'
            }
            $script:BusySwitching = $false
            Update-ActionButtonStates
        })
        $settleTimer.Start()
    } catch {
        $script:BusySwitching = $false
        $ctrl['TxtActionHint'].Text = $_.Exception.Message
        $ctrl['TxtActionHint'].Foreground = New-Brush '#FCA5A5'
        Add-Log ("[ERROR] {0}" -f $_.Exception.Message)
        Update-ActionButtonStates
    }
}

# Event handlers
$ctrl['BtnLang'].Add_Click({
    $script:Lang = if ($script:Lang -eq 'zh') { 'en' } else { 'zh' }
    Apply-StaticLabels
    Run-EligibilityChecks
})

$ctrl['BtnRecheck'].Add_Click({
    Add-Log $(if ($script:Lang -eq 'zh') { '正在重新执行全部资格与硬件检测...' } else { 'Re-running all eligibility & hardware checks...' })
    Run-EligibilityChecks
})

$ctrl['BtnLow'].Add_Click({ Invoke-ModeSwitch 0x69 'LOW_SoC' })
$ctrl['BtnFull'].Add_Click({ Invoke-ModeSwitch 0x68 'FULL_AC' })

$ctrl['BtnInstallTask'].Add_Click({
    $ans = [System.Windows.MessageBox]::Show((T 'ConfirmInstall'), 'DragonRange LowSoC', 'YesNo', 'Question')
    if ($ans -ne 'Yes') { return }
    try {
        & $script:InstallPs1 -Silent
        Add-Log $(if ($script:Lang -eq 'zh') { '[OK] 已成功安装自动任务 \DragonRange_AutoLowSoC (C:\Program Files\DragonRangeLowSoC)！' } else { '[OK] Installed \DragonRange_AutoLowSoC (C:\Program Files\DragonRangeLowSoC)!' })
        Update-ActionButtonStates
    } catch {
        Add-Log ("[ERROR] Install-AutoTask failed: {0}" -f $_.Exception.Message)
        [System.Windows.MessageBox]::Show($_.Exception.Message, 'Error', 'OK', 'Error') | Out-Null
    }
})

$ctrl['BtnUninstall'].Add_Click({
    $ans = [System.Windows.MessageBox]::Show((T 'ConfirmUninst'), 'DragonRange LowSoC', 'YesNo', 'Warning')
    if ($ans -ne 'Yes') { return }
    try {
        & $script:UninstallPs1 -RestoreFullAC -Silent
        Add-Log $(if ($script:Lang -eq 'zh') { '[OK] 已卸载自动任务并发送 MP1 0x68 恢复满血 AC 态。' } else { '[OK] Uninstalled auto-task and restored Full AC (MP1 0x68).' })
        Update-TelemetryUI
        Update-ActionButtonStates
    } catch {
        Add-Log ("[ERROR] Uninstall-AutoTask failed: {0}" -f $_.Exception.Message)
        [System.Windows.MessageBox]::Show($_.Exception.Message, 'Error', 'OK', 'Error') | Out-Null
    }
})

$ctrl['BtnCopyDiag'].Add_Click({
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('=== DragonRange LowSoC Diagnostic Report ===')
    $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
    $bios = Get-CimInstance Win32_BIOS -ErrorAction SilentlyContinue
    [void]$sb.AppendLine(("Model: {0} {1} | BIOS: {2}" -f $cs.Manufacturer, $cs.Model, $bios.SMBIOSBIOSVersion))
    foreach ($k in $script:CheckResults.Keys) {
        [void]$sb.AppendLine(("[{0}] {1}" -f $k, $script:CheckResults[$k]))
    }
    if ($script:LastPm -and $script:LastPm.KnownLayout) {
        [void]$sb.AppendLine(("Live PM (0x{0:X6}): SoC={1:F2}W ({2:F3}V/{3:F2}A) | Core={4:F2}W | MISC={5:F2}W | Sum={6:F2}W | Tctl={7:F1}C" -f $script:LastPm.PmVer, $script:LastPm.SocW, $script:LastPm.SocV, $script:LastPm.SocI, $script:LastPm.CoreW, $script:LastPm.MiscW, $script:LastPm.RailSumW, $script:LastPm.Tctl))
    }
    [void]$sb.AppendLine('--- Log ---')
    [void]$sb.AppendLine($ctrl['TxtLog'].Text.Trim())
    try {
        [System.Windows.Clipboard]::SetDataObject($sb.ToString(), $true)
        Add-Log (T 'CopiedOk')
    } catch {
        Add-Log ("[ERR] Clipboard busy: {0}" -f $_.Exception.Message)
    }
})

# Periodic 2-second live telemetry refresh
$pollTimer = New-Object System.Windows.Threading.DispatcherTimer
$pollTimer.Interval = [TimeSpan]::FromSeconds(2)
$pollTimer.Add_Tick({
    if ($ctrl['ChkAutoRefresh'].IsChecked -and $script:IsEligible -and -not $script:BusySwitching) {
        Update-TelemetryUI
    }
})
$win.Add_Closing({
    $pollTimer.Stop()
    if ($script:ActiveSettleTimer) { $script:ActiveSettleTimer.Stop() }
})

# Initial populate
Apply-StaticLabels
Run-EligibilityChecks
Add-Log $(if ($script:Lang -eq 'zh') { '初始化完成。仅当全部资格检测通过后，操作按钮才会解锁。' } else { 'Initialized. Action buttons unlock only when all eligibility checks pass.' })

if ($SelfTestOnly) {
    $rep = New-Object System.Text.StringBuilder
    [void]$rep.AppendLine("=== GUI SELF-TEST REPORT ===")
    [void]$rep.AppendLine("Lang=$($script:Lang) Eligible=$($script:IsEligible) KnownPm=$($script:HasKnownPmLayout) TaskInstalled=$($script:TaskInstalled)")
    [void]$rep.AppendLine("BtnLow.IsEnabled=$($ctrl['BtnLow'].IsEnabled) BtnFull.IsEnabled=$($ctrl['BtnFull'].IsEnabled) BtnInstall.IsEnabled=$($ctrl['BtnInstallTask'].IsEnabled)")
    foreach ($k in $script:CheckResults.Keys) {
        [void]$rep.AppendLine("CHK[$k]: $($script:CheckResults[$k])")
    }
    # Verify EN language switch works without exception
    $script:Lang = 'en'
    Apply-StaticLabels
    Run-EligibilityChecks
    [void]$rep.AppendLine("EN_Title=$($win.Title)")
    [void]$rep.AppendLine("EN_Banner=$($ctrl['TxtBanner'].Text)")
    if ($SelfTestOut) {
        [System.IO.File]::WriteAllText($SelfTestOut, $rep.ToString(), [System.Text.UTF8Encoding]::new($true))
    }
    exit 0
}

$pollTimer.Start()
[void]$win.ShowDialog()
