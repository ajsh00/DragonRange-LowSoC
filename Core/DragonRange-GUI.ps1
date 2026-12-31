# DragonRange-LowSoC v1.0.1. WPF controls stay on the STA dispatcher.
param([switch]$SelfTestOnly, [string]$SelfTestOut='')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SoC.Common.ps1')
if ($SelfTestOut) {
    if (-not $SelfTestOnly) { throw 'SelfTestOut requires SelfTestOnly.' }
    $SelfTestOut = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($SelfTestOut)
}
$elevate = -not (Test-DrAdmin) -and -not $SelfTestOnly
if ($elevate -or [Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA' -or (Test-DrHostRelaunch)) {
    $opts = @()
    if ($SelfTestOnly) { $opts += '-SelfTestOnly' }
    if ($SelfTestOut) { $opts += @('-SelfTestOut',('"{0}"' -f $SelfTestOut)) }
    exit (Start-DrHost -File $PSCommandPath -Options $opts -Elevate:$elevate -Hidden)
}
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
$script:WorkerFile = Join-Path $PSScriptRoot 'GuiWorker.ps1'
$script:PawnUrl = 'https://github.com/namazso/PawnIO.Setup/releases'
$script:ModUrl = 'https://github.com/namazso/PawnIO.Modules/releases/tag/0.2.12'
$script:Lang = if ([Globalization.CultureInfo]::CurrentUICulture.Name -like 'zh*' -or
    [Globalization.CultureInfo]::InstalledUICulture.Name -like 'zh*') { 'zh' } else { 'en' }
$script:IsEligible = $false
$script:ManualLowVerified = $false
$script:LastReading = $null
$script:Preflight = $null
$script:Task = $null
$script:Receipt = $false
$script:Work = $null
$script:Power = 'Unknown'
$script:CheckResults = [ordered]@{}
$script:LastReadError = ''
$script:ManualResults = @{}
$script:ReportIdentity = ''
$script:LastSwitch = $null
$script:CloseAfterWork = $false
$script:DialogOpen = $false
$script:WorkerFault = ''
$script:HintKind = ''

function LocalText([string]$Zh,[string]$En) {
    if ($script:Lang -eq 'zh') { return $Zh }
    return $En
}

# Localization dictionary
$L = @{
    zh = @{
        Title           = 'DragonRange LowSoC — AMD Dragon Range 免拔插 SoC 省电工具'
        HeaderTitle     = 'DragonRange LowSoC'
        HeaderSub       = 'AMD Dragon Range 笔记本 · SoC 电源管理'
        BtnLang         = 'English'
        BtnRecheck      = '重新检测'
        SecChecks       = '查看 7 项检查'
        HideChecks      = '收起检查'
        SecTelemetry    = '实时状态'
        SecActions      = '自动省电'
        SecLog          = '运行日志与报告'
        Chk1Name        = '管理员权限'
        Chk2Name        = '笔记本机型识别'
        IgnoreForm      = '忽略机型限制，继续运行…'
        OverrideHint    = '实验模式仅允许手动切换。点击“重新检测”可退出。'
        ConfirmOverride = '无法确认这台设备是笔记本。桌面主板和非标准固件未经验证，切换可能引起卡死、蓝屏或数据丢失。请先保存工作。继续只会重新检查芯片、驱动和固件，不会自动切换。仅本窗口有效，无法安装自启。仍要继续吗？'
        Chk3Name        = 'Dragon Range 芯片校验'
        Chk4Name        = '官方 PawnIO WHQL 驱动'
        Chk5Name        = '签名模块 RyzenSMU.bin'
        Chk6Name        = 'MP1 SMU 邮箱与固件探测'
        Chk7Name        = '安全环境与兼容性提示'
        FixDownloadPawn = '下载官方 PawnIO'
        FixDownloadMod  = '获取官方模块'
        FixEnableAc     = '一键启用 AC 适配器'
        BannerReady     = '必要检查已通过，可以手动切换。'
        BannerBlocked   = '必要检查未通过，已锁定硬件切换。'
        CardMode        = '估算模式'
        CardSoc         = 'SoC 功耗'
        CardPower       = '三路合计功耗'
        CardTemp        = 'CPU 温度'
        ModeLow         = '省电模式'
        ModeFull        = '性能模式'
        ModeUnknown     = '无法确认'
        BtnLow          = '进入省电模式'
        BtnFull         = '恢复性能模式'
        BtnInstallTask  = '安装或更新任务'
        BtnUninstall    = '卸载自动任务…'
        BtnCopyDiag     = '复制诊断报告'
        BtnCopyCompat   = '复制兼容性结果'
        CompatHint      = '仅含机型、固件和本轮手动切换结果，不会自动上传。'
        CompatCopied    = '已复制兼容性结果。分享前请检查设备信息。'
        ChkAutoRefresh  = '每 2 秒刷新'
        TaskInstalled   = '已启用'
        TaskNotInst     = '未安装'
        LockNeedManual  = '请先手动进入省电模式，确认读数和系统稳定性。'
        LockUnlocked    = '两次读数已达标。请确认系统稳定后再安装。'
        FooterSafe      = '模式根据电压估算  ·  自动任务可在开机、登录、唤醒和电源变化时重新应用省电模式'
        SwitchingWait   = '正在执行硬件检查和切换，随后将重新采样…'
        CopiedOk        = '已复制诊断报告。分享前请检查其中的设备信息。'
        ConfirmInstall  = '请确认本次手动省电测试期间系统稳定。继续将部署到 Program Files，并注册或更新系统任务，在开机、登录、唤醒、电源变化时自动应用省电模式。确认稳定并安装？'
        ConfirmUninst   = '是否在删除任务和清理运行文件的同时尝试恢复性能模式？「是」卸载并尝试恢复，「否」只卸载，「取消」不做改动。'
    }
    en = @{
        Title           = 'DragonRange LowSoC — Plugless Low-SoC Utility for AMD Dragon Range'
        HeaderTitle     = 'DragonRange LowSoC'
        HeaderSub       = 'SoC power control for AMD Dragon Range laptops'
        BtnLang         = '中文'
        BtnRecheck      = 'Re-Check'
        SecChecks       = 'Show 7 checks'
        HideChecks      = 'Hide checks'
        SecTelemetry    = 'Live readings'
        SecActions      = 'Automation'
        SecLog          = 'Activity and reports'
        Chk1Name        = 'Administrator Privileges'
        Chk2Name        = 'Laptop form factor'
        IgnoreForm      = 'Ignore form factor…'
        OverrideHint    = 'Experimental manual mode. Select Re-Check to exit.'
        ConfirmOverride = 'This machine could not be confirmed as a laptop. Desktop boards and nonstandard firmware are unverified. Switching could cause crashes or data loss. Save your work first. Continue to recheck the chip, driver and firmware without switching modes? This window only. Automation is unavailable.'
        Chk3Name        = 'Dragon Range processor'
        Chk4Name        = 'Official PawnIO WHQL Driver'
        Chk5Name        = 'Signed RyzenSMU.bin Module'
        Chk6Name        = 'MP1 mailbox and firmware'
        Chk7Name        = 'Security & Compatibility Advisory'
        FixDownloadPawn = 'Download PawnIO'
        FixDownloadMod  = 'Get Official Module'
        FixEnableAc     = 'Enable AC Adapter'
        BannerReady     = 'Required checks passed. Manual switching is available.'
        BannerBlocked   = 'Required checks failed. Mode switching is disabled.'
        CardMode        = 'Estimated mode'
        CardSoc         = 'SoC power'
        CardPower       = 'Rail power sum'
        CardTemp        = 'CPU temperature'
        ModeLow         = 'Low SoC'
        ModeFull        = 'Full AC'
        ModeUnknown     = 'Unknown'
        BtnLow          = 'Enter Low SoC'
        BtnFull         = 'Restore Full AC'
        BtnInstallTask  = 'Install or update'
        BtnUninstall    = 'Remove auto-task…'
        BtnCopyDiag     = 'Copy diagnostics'
        BtnCopyCompat   = 'Copy compatibility report'
        CompatHint      = 'Device, firmware and manual results only. No automatic upload.'
        CompatCopied    = 'Compatibility report copied. Review the device details before sharing.'
        ChkAutoRefresh  = 'Refresh every 2 seconds'
        TaskInstalled   = 'Enabled'
        TaskNotInst     = 'Not installed'
        LockNeedManual  = 'First verify Low SoC manually and check stability.'
        LockUnlocked    = 'Two readings match Low. Confirm system stability before enabling automation.'
        FooterSafe      = 'Voltage-based estimates  |  Automation can reapply Low on boot, logon, wake and power changes'
        SwitchingWait   = 'Checking the device, applying the request and sampling again…'
        CopiedOk        = 'Report copied. Review the device information before sharing.'
        ConfirmInstall  = 'Confirm that the manual Low test was stable. Install or update the SYSTEM task in Program Files for boot, logon, wake and AC/DC changes?'
        ConfirmUninst   = 'Also try to restore Full AC? Yes removes and restores, No only removes the task and runtime files. Cancel leaves everything unchanged.'
    }
}

function T([string]$key) { return $L[$script:Lang][$key] }

# Modern dark-mode WPF XAML (responsive sizing + ScrollViewer for 1080p@150% DPI laptops)
$xamlStr = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="DragonRange LowSoC" Width="880" Height="690" MinWidth="780" MinHeight="560"
        WindowStartupLocation="CenterScreen" Background="#0D1523" Foreground="#F8FAFC"
        FontFamily="Segoe UI, Microsoft YaHei UI" UseLayoutRounding="True" TextOptions.TextFormattingMode="Display">
    <Window.Resources>
        <Style x:Key="CardBorder" TargetType="Border">
            <Setter Property="Background" Value="#182437"/>
            <Setter Property="BorderBrush" Value="#334155"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="CornerRadius" Value="8"/>
            <Setter Property="Padding" Value="14,12"/>
        </Style>
        <Style x:Key="MetricCard" TargetType="Border">
            <Setter Property="Background" Value="#101C2D"/>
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
        <Border Grid.Row="0" Background="#1E293B" BorderBrush="#334155" BorderThickness="0,0,0,1" Padding="18,10">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <StackPanel Grid.Column="0">
                    <StackPanel Orientation="Horizontal">
                        <TextBlock x:Name="TxtHeaderTitle" Text="DragonRange LowSoC" FontSize="20" FontWeight="Bold" Foreground="#F8FAFC"/>
                        <Border Background="#23405A" CornerRadius="4" Padding="6,2" Margin="10,3,0,2" VerticalAlignment="Center">
                            <TextBlock Text="v1.0.1" FontSize="11" FontWeight="Bold" Foreground="#8CD6FF"/>
                        </Border>
                    </StackPanel>
                    <TextBlock x:Name="TxtHeaderSub" Text="" FontSize="12" Foreground="#94A3B8" Margin="0,2,0,0"/>
                </StackPanel>
                <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                    <Button x:Name="BtnRecheck" Style="{StaticResource BaseBtn}" Background="#334155" Margin="0,0,8,0" Content="Re-Check"/>
                    <Button x:Name="BtnLang" Style="{StaticResource BaseBtn}" Background="#334155" Content="EN / 中文"/>
                </StackPanel>
            </Grid>
        </Border>

        <!-- Scrollable Main Body -->
        <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" Padding="16,12">
            <StackPanel>

                <!-- Only expand the full list when it needs attention. -->
                <Border x:Name="BannerBox" CornerRadius="7" Padding="12,7" Margin="0,0,0,10" Background="#1E293B" BorderBrush="#475569" BorderThickness="1">
                    <Grid>
                        <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                        <TextBlock x:Name="TxtBanner" FontSize="13" FontWeight="SemiBold" TextWrapping="Wrap" VerticalAlignment="Center" Foreground="#F8FAFC"/>
                        <Button x:Name="BtnChecks" Grid.Column="1" Style="{StaticResource BaseBtn}" Background="#24354C" Margin="12,0,0,0" FontSize="12" Padding="11,5"/>
                    </Grid>
                </Border>
                <Border x:Name="CheckDetails" Style="{StaticResource CardBorder}" Margin="0,0,0,10" Visibility="Collapsed">
                    <StackPanel x:Name="PanelChecks"/>
                </Border>

                <!-- Live status, manual commands and feedback stay together. -->
                <Border Style="{StaticResource CardBorder}" Margin="0,0,0,10">
                    <StackPanel>
                        <Grid Margin="0,0,0,10">
                            <TextBlock x:Name="TxtSecTelemetry" FontSize="15" FontWeight="SemiBold" Foreground="#F1F5F9" VerticalAlignment="Center"/>
                            <CheckBox x:Name="ChkAutoRefresh" HorizontalAlignment="Right" VerticalAlignment="Center" IsChecked="True" Foreground="#CBD5E1" FontSize="12"/>
                        </Grid>
                        <UniformGrid Columns="4" Margin="-4,0">
                            <Border Style="{StaticResource MetricCard}" Margin="4,0">
                                <StackPanel>
                                    <TextBlock x:Name="LblCardMode" FontSize="12" Foreground="#ACBDD2"/>
                                    <TextBlock x:Name="ValMode" Text="--" TextWrapping="Wrap" FontSize="18" FontWeight="SemiBold" Foreground="#F8FAFC" Margin="0,4,0,2"/>
                                    <TextBlock x:Name="ValModeSub" Text="PMVer: --" FontSize="11.5" Foreground="#9FB0C7"/>
                                </StackPanel>
                            </Border>
                            <Border Style="{StaticResource MetricCard}" Margin="4,0">
                                <StackPanel>
                                    <TextBlock x:Name="LblCardSoc" FontSize="12" Foreground="#ACBDD2"/>
                                    <TextBlock x:Name="ValSocW" Text="-- W" FontSize="20" FontWeight="SemiBold" Foreground="#34D399" Margin="0,2,0,2"/>
                                    <TextBlock x:Name="ValSocVA" Text="-- V · -- A" TextWrapping="Wrap" FontSize="12" Foreground="#ACBDD2"/>
                                </StackPanel>
                            </Border>
                            <Border Style="{StaticResource MetricCard}" Margin="4,0">
                                <StackPanel>
                                    <TextBlock x:Name="LblCardPower" FontSize="12" Foreground="#ACBDD2"/>
                                    <TextBlock x:Name="ValSumW" Text="-- W" FontSize="20" FontWeight="SemiBold" Foreground="#38BDF8" Margin="0,2,0,2"/>
                                    <TextBlock x:Name="ValCoreMisc" TextWrapping="Wrap" Text="Core -- · MISC --" FontSize="12" Foreground="#ACBDD2"/>
                                </StackPanel>
                            </Border>
                            <Border Style="{StaticResource MetricCard}" Margin="4,0">
                                <StackPanel>
                                    <TextBlock x:Name="LblCardTemp" FontSize="12" Foreground="#ACBDD2"/>
                                    <TextBlock x:Name="ValTemp" Text="-- °C" FontSize="20" FontWeight="SemiBold" Foreground="#FBBF24" Margin="0,2,0,2"/>
                                    <TextBlock x:Name="ValPowerSrc" Text="--" FontSize="12" Foreground="#ACBDD2"/>
                                </StackPanel>
                            </Border>
                        </UniformGrid>
                        <UniformGrid Columns="2" Margin="-5,12,-5,8">
                            <Button x:Name="BtnLow" Style="{StaticResource BaseBtn}" Background="#52E0B1" Foreground="#072C27" Height="42" FontSize="14" Margin="5,0" ToolTip="Low SoC · MP1 0x69"/>
                            <Button x:Name="BtnFull" Style="{StaticResource BaseBtn}" Background="#334964" Foreground="#F2F7FF" Height="42" FontSize="14" Margin="5,0" ToolTip="Full AC · MP1 0x68"/>
                        </UniformGrid>
                        <TextBlock x:Name="TxtActionHint" Text="" FontSize="12.5" Foreground="#A8B9CD" Margin="1,0" TextWrapping="Wrap" MinHeight="18"/>
                    </StackPanel>
                </Border>

                <Border Style="{StaticResource CardBorder}" Margin="0,0,0,10">
                    <Grid>
                        <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                        <StackPanel VerticalAlignment="Center" Margin="0,0,12,0">
                            <WrapPanel>
                                <TextBlock x:Name="TxtSecActions" FontSize="14" FontWeight="SemiBold" Foreground="#F1F5F9" Margin="0,0,10,0"/>
                                <TextBlock x:Name="TxtTaskStatus" FontSize="12" FontWeight="SemiBold" Foreground="#CBD5E1" VerticalAlignment="Center" TextWrapping="Wrap"/>
                            </WrapPanel>
                            <TextBlock x:Name="TxtTaskLockHint" FontSize="12" Foreground="#BAC8D9" Margin="0,4,0,0" TextWrapping="Wrap"/>
                        </StackPanel>
                        <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                            <Button x:Name="BtnInstallTask" Style="{StaticResource BaseBtn}" Background="#2563EB" FontSize="12" Margin="0,0,8,0"/>
                            <Button x:Name="BtnUninstall" Style="{StaticResource BaseBtn}" Background="#3B3441" Foreground="#FFC7C7" FontSize="12"/>
                        </StackPanel>
                    </Grid>
                </Border>

                <!-- Local reports and activity -->
                <Border Style="{StaticResource CardBorder}">
                    <StackPanel>
                        <Grid Margin="0,0,0,6">
                            <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                            <TextBlock x:Name="TxtSecLog" FontSize="14" FontWeight="SemiBold" Foreground="#F1F5F9" VerticalAlignment="Center" TextWrapping="Wrap"/>
                            <StackPanel Grid.Column="1" Orientation="Horizontal">
                                <Button x:Name="BtnCopyCompat" Style="{StaticResource BaseBtn}" Background="#075985" FontSize="12" Padding="10,5" Margin="0,0,8,0"/>
                                <Button x:Name="BtnCopyDiag" Style="{StaticResource BaseBtn}" Background="#334155" FontSize="12" Padding="10,5"/>
                            </StackPanel>
                        </Grid>
                        <TextBox x:Name="TxtLog" Height="96" IsReadOnly="True" VerticalScrollBarVisibility="Auto"
                                 TextWrapping="Wrap" Background="#0B1120" Foreground="#CBD5E1" BorderBrush="#334155"
                                 FontFamily="Consolas, Microsoft YaHei UI" FontSize="12" Padding="8"/>
                    </StackPanel>
                </Border>

            </StackPanel>
        </ScrollViewer>

        <!-- Bottom Safety Footer -->
        <Border Grid.Row="2" Background="#0B1120" BorderBrush="#1E293B" BorderThickness="0,1,0,0" Padding="14,7">
            <TextBlock x:Name="TxtFooterSafe" FontSize="11.5" Foreground="#A5B4C8" HorizontalAlignment="Center" TextWrapping="Wrap"/>
        </Border>
    </Grid>
</Window>
'@

$reader = New-Object System.Xml.XmlNodeReader ([xml]$xamlStr)
$win = [Windows.Markup.XamlReader]::Load($reader)
$win.Height=[Math]::Max($win.MinHeight,[Math]::Min($win.Height,[Windows.SystemParameters]::WorkArea.Height - 16))

# Bind controls
$ctrl = @{}
foreach ($n in @(
    'TxtHeaderTitle','TxtHeaderSub','BtnRecheck','BtnLang','BtnChecks','CheckDetails','PanelChecks',
    'BannerBox','TxtBanner','TxtSecTelemetry','ChkAutoRefresh','LblCardMode','ValMode','ValModeSub',
    'LblCardSoc','ValSocW','ValSocVA','LblCardPower','ValSumW','ValCoreMisc','LblCardTemp','ValTemp','ValPowerSrc',
    'TxtSecActions','BtnLow','BtnFull','TxtActionHint','TxtTaskStatus','TxtTaskLockHint',
    'BtnInstallTask','BtnUninstall','TxtSecLog','BtnCopyDiag','BtnCopyCompat','TxtLog','TxtFooterSafe'
)) {
    $ctrl[$n] = $win.FindName($n)
}

function Add-Log([string]$msg) {
    $ts = Get-Date -Format 'HH:mm:ss'
    if ($ctrl['TxtLog'].Text.Length -gt 48000) { $ctrl['TxtLog'].Text = $ctrl['TxtLog'].Text.Substring(16000) }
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
    $t1.TextWrapping = 'Wrap'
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

function Set-DrCheckDetails([bool]$Open) {
    $ctrl['CheckDetails'].Visibility=if ($Open) { 'Visible' } else { 'Collapsed' }
    $ctrl['BtnChecks'].Content=if ($Open) { (T 'HideChecks') + '  −' } else { (T 'SecChecks') + '  +' }
}

function Apply-StaticLabels {
    $win.Title                   = T 'Title'
    $ctrl['TxtHeaderTitle'].Text = T 'HeaderTitle'
    $ctrl['TxtHeaderSub'].Text   = T 'HeaderSub'
    $ctrl['BtnLang'].Content     = T 'BtnLang'
    $ctrl['BtnRecheck'].Content  = T 'BtnRecheck'
    Set-DrCheckDetails ($ctrl['CheckDetails'].Visibility -eq 'Visible')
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
    $ctrl['BtnCopyCompat'].Content  = T 'BtnCopyCompat'
    $ctrl['BtnCopyCompat'].ToolTip  = T 'CompatHint'
    $ctrl['ChkAutoRefresh'].Content = T 'ChkAutoRefresh'
    $ctrl['TxtFooterSafe'].Text     = T 'FooterSafe'
}


function Set-DrHint([string]$Message, [string]$Color='#94A3B8') {
    $ctrl['TxtActionHint'].Text = $Message
    $ctrl['TxtActionHint'].Foreground = New-Brush $Color
}

function Get-DrHintText([string]$Kind) {
    switch ($Kind) {
        'Ready' { LocalText '首次切换请保持插电，先保存工作。' 'Save your work and stay on AC power for the first manual test.' }
        'Blocked' { LocalText '请先查看上方未通过的检查项。' 'Review the failed checks above.' }
        'Retest' { LocalText '读数已变化或不可用，请重新手动测试。' 'Readings changed or unavailable. Retest before installing.' }
        'NoTelemetry' { LocalText '没有有效读数，暂时无法验证切换效果。请查看日志。' 'Telemetry unavailable. The result cannot be verified. Check the log.' }
    }
}

function Add-DrCheck($Name,$Index,$State,$Text,$Button='',$Action=$null) {
    $script:CheckResults[$Name] = "$State | $Text"
    [void]$ctrl['PanelChecks'].Children.Add((Build-CheckRow $State (T "Chk$($Index)Name") $Text $Button $Action))
}

function Show-DrChecks($c) {
    $script:CheckResults = [ordered]@{}
    $ctrl['PanelChecks'].Children.Clear()
    $script:IsEligible = $false
    if (-not $c) {
        $ctrl['BannerBox'].Background=New-Brush '#1E293B'
        $ctrl['BannerBox'].BorderBrush=New-Brush '#475569'
        $ctrl['TxtBanner'].Foreground=New-Brush '#CBD5E1'
        $ctrl['TxtBanner'].Text = if ($script:WorkerFault) { T 'BannerBlocked' } else { LocalText '正在检测…' 'Checking…' }
        return
    }
    if ($c.Admin) { Add-DrCheck Admin 1 PASS (LocalText '已获取管理员权限' 'Elevated administrator') }
    else { Add-DrCheck Admin 1 FAIL (LocalText '未提权，请通过 Launch-GUI.cmd 启动。' 'Not elevated. Use Launch-GUI.cmd.') }

    $form=$c.Form
    if ($c.ManualOverride) {
        Add-DrCheck FormFactor 2 WARN ((T 'OverrideHint')+" · $($form.Kind) / SMBIOS $($form.Chassis)")
    } elseif ($form.Kind -eq 'Laptop') {
        $evidence=if ($form.Basis -eq 'Chassis') {
            LocalText "笔记本 · 机身类型 $($form.Chassis)" "Laptop · Chassis $($form.Chassis)"
        } else {
            LocalText '笔记本 · Windows 识别为移动平台' 'Laptop · Windows reports a mobile system'
        }
        Add-DrCheck FormFactor 2 PASS $evidence
    } else {
        $reason=switch ($form.Kind) {
            'Conflict' { LocalText '设备信息冲突，请复制诊断报告' 'Conflicting system data. Copy diagnostics.' }
            'NonLaptop' { LocalText '设备信息显示为非笔记本' 'Non-laptop platform detected.' }
            default { LocalText '无法确认笔记本机型，请重新检测或复制诊断报告' 'Laptop status unknown. Recheck or copy diagnostics.' }
        }
        $detail="$reason · SMBIOS $($form.Chassis) / PC $($form.SystemType)"
        if ($c.Admin -and $c.Amd -and $c.Hash -and -not $c.ModuleError) {
            Add-DrCheck FormFactor 2 FAIL $detail (T 'IgnoreForm') { Request-DrManualOverride }
        } else { Add-DrCheck FormFactor 2 FAIL $detail }
    }

    $p = $c.Probe
    $name = $c.Cpu.Trim()
    if ($p) {
        $chip = if (Test-DrChip $p) { 'PASS' } else { 'FAIL' }
        $detail = '{0} | CodeName={1} · SMU 0x{2:X8}' -f $name,$p.CodeName,$p.SmuVer
        if ($c.Vortex) { $detail += ' · AMD Vortex__' }
        Add-DrCheck CPU 3 $chip $detail
    } elseif (-not $c.Vendor) { Add-DrCheck CPU 3 FAIL (LocalText '无法获取处理器厂商' 'CPU vendor unavailable') }
    elseif (-not $c.Amd) { Add-DrCheck CPU 3 FAIL "$name | AMD Dragon Range required" }
    else { Add-DrCheck CPU 3 WARN ($name + (LocalText ' · 等待芯片实检' ' · Silicon check pending')) }

    if ($c.DriverError) { Add-DrCheck PawnIO 4 FAIL $c.DriverError (T 'FixDownloadPawn') { Start-Process $script:PawnUrl } }
    else { Add-DrCheck PawnIO 4 PASS (LocalText '驱动运行中，签名校验通过' 'Running, signature verified') }
    if ($c.ModuleError -or $c.Hash.Length -lt 12) {
        $detail = if ($c.ModuleError) { $c.ModuleError } else { 'Module not verified.' }
        Add-DrCheck Module 5 FAIL $detail (T 'FixDownloadMod') { Start-Process $script:ModUrl }
    }
    else { Add-DrCheck Module 5 PASS ('v0.2.12 · SHA-256 ' + $c.Hash.Substring(0,12) + '…') }

    $ok = $p -and (Test-DrMailbox $p.Mp1Rsp)
    if ($c.ProbeError) { Add-DrCheck MP1 6 FAIL $c.ProbeError }
    elseif (-not $p) { Add-DrCheck MP1 6 WARN (LocalText '尚未完成探测' 'Probe pending') }
    elseif (-not $ok) { Add-DrCheck MP1 6 FAIL ('MP1 RSP=0x{0:X8}' -f $p.Mp1Rsp) }
    else {
        $pmState = if ($p.PmVer -in @(0x540208,0x540108,0x540005)) { 'PASS' } else { 'WARN' }
        $detail = 'RSP=0x{0:X2} · PM Table 0x{1:X6}' -f $p.Mp1Rsp,$p.PmVer
        if ($pmState -eq 'WARN') { $detail += LocalText ' · 未知布局，无法确认切换结果' ' · Unknown layout. Cannot verify mode.' }
        Add-DrCheck MP1 6 $pmState $detail
    }
    $secure = if ($null -eq $c.SecureBoot) { '?' } elseif ($c.SecureBoot -eq 1) { 'ON' } else { 'OFF' }
    $notes = @("Secure Boot $secure")
    $advisory = 'INFO'
    if ($c.Monitor) { $notes += 'HWiNFO' }
    if ($c.Tuning) { $advisory='WARN'; $notes += LocalText '调优程序运行中，注意稳定性' 'Tuning software active. Check stability.' }
    if ($c.Services.Count) { $advisory='WARN'; $notes += 'Anti-cheat ' + ($c.Services -join ', ') }
    if ($script:Power -eq 'DC') { $notes += LocalText '检测时外接电源离线' 'AC offline at last check' }
    if ($c.Adapter -eq 'Disabled') {
        $notes += LocalText 'AC 适配器已禁用，可选修复' 'AC adapter disabled. Optional repair.'
        Add-DrCheck Advisory 7 WARN ($notes -join '  |  ') (T 'FixEnableAc') { Start-DrWork EnableAC }
    } else {
        if ($c.Adapter -ne 'OK') { $notes += LocalText '适配器状态未知' 'Adapter status unknown' }
        Add-DrCheck Advisory 7 $advisory ($notes -join '  |  ')
    }

    $script:IsEligible = -not (Get-DrBlockReason $c)
    $warn = [bool]($script:CheckResults.Values -like 'WARN*')
    if (-not $script:IsEligible) {
        $color='#450A0A'; $fg='#FECACA'; $banner=T 'BannerBlocked'
    } elseif ($c.ManualOverride) {
        $color='#452103'; $fg='#FDE68A'; $banner=T 'OverrideHint'
    } elseif ($warn) {
        $color='#452103'; $fg='#FDE68A'; $banner=LocalText '必要检查已通过，请先查看警告项。' 'Required checks passed. Review warnings first.'
    } else { $color='#064E3B'; $fg='#A7F3D0'; $banner=T 'BannerReady' }
    if ($script:IsEligible -and $script:LastSwitch.Issue -and -not $c.ManualOverride) {
        $color='#452103'; $fg='#FDE68A'
        $banner=if ($script:LastSwitch.Acknowledged) {
            LocalText '已收到固件回执，但切换效果未确认。请查看按钮下方的结果。' 'Firmware acknowledged. The mode change is unconfirmed. See the result below.'
        } else {
            LocalText '切换未成功，请查看按钮下方的错误码和建议。' 'Switch unsuccessful. See the error ID and advice below.'
        }
    }
    $ctrl['BannerBox'].Background=New-Brush $color
    $ctrl['BannerBox'].BorderBrush=New-Brush $color
    $ctrl['TxtBanner'].Foreground=New-Brush $fg
    $ctrl['TxtBanner'].Text=$banner
}

function Update-TelemetryUI($Reading) {
    $script:LastReading = $null
    $ctrl['ValPowerSrc'].Text = switch ($script:Power) {
        'AC' { LocalText 'AC 插电供电' 'AC plugged in' }
        'DC' { LocalText '外接电源离线 (DC)' 'AC offline (DC)' }
        default { LocalText '供电状态未知' 'Power unknown' }
    }
    $mode = Get-DrMode $Reading.Pm
    if (-not $script:IsEligible -or $mode -eq 'Unknown' -or -not $Reading.At) {
        $script:ManualLowVerified = $false
        $ctrl['ValMode'].Text=T 'ModeUnknown'
        $ctrl['ValMode'].Foreground=New-Brush '#94A3B8'
        $ctrl['ValModeSub'].Text='--'
        $ctrl['ValSocW'].Text='-- W'
        $ctrl['ValSocVA'].Text='-- V · -- A'
        $ctrl['ValSumW'].Text='-- W'
        $ctrl['ValCoreMisc'].Text='Core -- · MISC --'
        $ctrl['ValTemp'].Text='-- °C'
        if ($Reading.Error -and $Reading.Error -ne $script:LastReadError) { Add-Log "[PM] $($Reading.Error)" }
        $script:LastReadError = $Reading.Error
        return
    }
    $script:LastReadError = ''
    $script:LastReading = $Reading
    $pm = $Reading.Pm
    if ($mode -ne 'Low') { $script:ManualLowVerified=$false }
    $color = if ($mode -eq 'Low') { '#34D399' } else { '#FBBF24' }
    $ctrl['ValMode'].Text=T "Mode$mode"
    $ctrl['ValMode'].Foreground=New-Brush $color
    $ctrl['ValModeSub'].Text=('0x{0:X6} · {1:HH:mm:ss}' -f $pm.PmVer, $Reading.At.ToLocalTime())
    $ctrl['ValSocW'].Text=('{0:F2} W' -f $pm.SocW)
    $ctrl['ValSocW'].Foreground=New-Brush $color
    $ctrl['ValSocVA'].Text=('{0:F3} V · {1:F2} A' -f $pm.SocV, $pm.SocI)
    $ctrl['ValSumW'].Text=('{0:F2} W' -f $pm.RailSumW)
    $ctrl['ValCoreMisc'].Text=('Core {0:F2}W · MISC {1:F2}W' -f $pm.CoreW, $pm.MiscW)
    $ctrl['ValTemp'].Text=('{0:F1} °C' -f $pm.Tctl)
    $ctrl['ValTemp'].Foreground=if ($pm.Tctl -le 68) { New-Brush '#34D399' } elseif ($pm.Tctl -le 80) { New-Brush '#FBBF24' } else { New-Brush '#F87171' }
}

function Update-ActionButtonStates {
    $idle = (-not $script:Work -or $script:Work.Name -eq 'Refresh') -and -not $script:Pending -and -not $script:CloseAfterWork
    $canAct = $script:IsEligible -and $idle
    $ctrl['BtnCopyDiag'].IsEnabled=$idle
    $ctrl['BtnCopyCompat'].IsEnabled=($idle -and $null -ne $script:Preflight)
    $ctrl['BtnLow'].IsEnabled=$canAct
    $ctrl['BtnFull'].IsEnabled=$canAct
    $ctrl['BtnLang'].IsEnabled=$idle
    $ctrl['BtnRecheck'].IsEnabled=$idle
    $ctrl['PanelChecks'].IsEnabled=$idle
    $ctrl['BtnChecks'].IsEnabled=($idle -and $null -ne $script:Preflight)
    $task = $script:Task
    $ctrl['TxtTaskStatus'].Text=switch ($task.Kind) {
        'Installed' { T 'TaskInstalled' }
        'Disabled' { LocalText '自动任务已禁用' 'Auto-task disabled' }
        'Missing' { if ($script:Receipt) { LocalText '任务已移除，仍有待清理的文件' 'Task removed. Cleanup pending.' } else { T 'TaskNotInst' } }
        'Unrecognized' { LocalText '同名任务不属于本工具，不会更改' 'Unrecognized task. No changes allowed.' }
        default { LocalText '无法确认自动任务状态' 'Task status unknown' }
    }
    $ctrl['TxtTaskStatus'].Foreground=if ($task.Kind -eq 'Installed') { New-Brush '#6EE7B7' } else { New-Brush '#CBD5E1' }
    $ctrl['BtnInstallTask'].IsEnabled=($canAct -and -not $script:Preflight.ManualOverride -and $script:ManualLowVerified -and ($task.Owned -or $task.Kind -eq 'Missing'))
    $ctrl['BtnUninstall'].IsEnabled=($idle -and ($task.Owned -or ($task.Kind -eq 'Missing' -and $script:Receipt)))
    $ctrl['TxtTaskLockHint'].Text=if ($script:Preflight.ManualOverride) { T 'OverrideHint' }
        elseif (-not $script:IsEligible -or (-not $task.Owned -and $task.Kind -ne 'Missing')) { '' }
        elseif ($script:ManualLowVerified) { T 'LockUnlocked' } else { T 'LockNeedManual' }
    $ctrl['TxtTaskLockHint'].Foreground=if ($script:ManualLowVerified) { New-Brush '#6EE7B7' } else { New-Brush '#FBBF24' }
}

function Set-DrWorkerFailure([string]$Job,[string]$Message) {
    $script:Pending=$null
    $script:HintKind=''
    if ($Job -ne 'Refresh') {
        $script:WorkerFault=$Message
        $script:LastSwitch=$null
        $script:Preflight=$null
        $script:Task=$null
        $script:Receipt=$false
        Show-DrChecks $null
        Set-DrCheckDetails $false
    }
    Update-TelemetryUI $null
    Set-DrHint "[ERROR] $Message" '#FCA5A5'
    Add-Log "[ERROR] $Message"
    Update-ActionButtonStates
}

function Complete-DrWork($Data) {
    $job = $Data.Job
    if ($Data.Warning) { Add-Log "[WARN] $($Data.Warning)" }
    if ($Data.Error -and $job -in @('Check','EnableAC','Low','Full')) {
        Set-DrWorkerFailure $job $Data.Error
        return
    }
    if ($job -in @('Check','EnableAC')) { $script:WorkerFault='' }
    if ($job -in @('Low','Full')) { $script:LastSwitch=$Data.Operation }
    elseif ($job -ne 'Refresh') { $script:LastSwitch=$null }
    $script:Power=$Data.Power
    if ($job -ne 'Refresh') {
        $script:HintKind=''
        $script:Task=$Data.Task
        $script:Receipt=$Data.Receipt
    }
    if ($job -in @('Check','EnableAC')) {
        $script:ManualResults=@{}
        $script:ReportIdentity=''
        $script:Preflight = $Data.Check
        Show-DrChecks $script:Preflight
        Set-DrCheckDetails (-not $script:IsEligible -or ([bool]($script:CheckResults.Values -like 'WARN*') -and -not $script:Preflight.ManualOverride))
    } elseif ($job -in @('Low','Full') -and $Data.Operation.Check) {
        # A change since the last GUI check must also lock the visible buttons.
        $fresh=$Data.Operation.Check
        foreach ($field in 'Adapter','Bios','Vortex','SecureBoot','Monitor','Tuning','Services') {
            $fresh | Add-Member -NotePropertyName $field -NotePropertyValue $script:Preflight.$field -Force
        }
        $script:Preflight=$fresh
        Show-DrChecks $fresh
        if (-not $script:IsEligible) { Set-DrCheckDetails $true }
    } elseif ($job -in @('Low','Full')) {
        # Lock failures have no new preflight but must replace the ready banner.
        Show-DrChecks $script:Preflight
    }
    $hadProof=$script:ManualLowVerified
    Update-TelemetryUI $Data.Reading
    if ($job -eq 'Refresh' -and $hadProof -and -not $script:ManualLowVerified) {
        $script:HintKind='Retest'
        Set-DrHint (Get-DrHintText $script:HintKind) '#FBBF24'
    } elseif ($job -eq 'Refresh' -and $script:HintKind -in @('NoTelemetry','Ready') -and -not $Data.Error) {
        $script:HintKind=if ($script:LastReading) { 'Ready' } else { 'NoTelemetry' }
        $hintColor=if ($script:LastReading) { '#BAC8D9' } else { '#FBBF24' }
        Set-DrHint (Get-DrHintText $script:HintKind) $hintColor
    }
    $message = ''
    $color = '#6EE7B7'
    if ($Data.Error) {
        $message = "[ERROR] $($Data.Error)"
        $color = '#FCA5A5'
        if ($job -ne 'Refresh') { $script:ManualLowVerified = $false }
    } elseif ($job -in @('Low','Full')) {
        $op = $Data.Operation
        Save-DrManualResult $Data
        $confirmed = ($op.Outcome -eq 'Confirmed' -and $op.Acknowledged -and $op.ExitCode -eq 0 -and
            $script:LastReading -and (Get-DrMode $script:LastReading.Pm) -eq $job)
        $script:ManualLowVerified = [bool]($confirmed -and $job -eq 'Low' -and -not $script:Preflight.ManualOverride)
        if ($op.Before.Pm) { Add-Log ('Before · ' + (Format-DrReading $op.Before)) }
        Add-Log ("[{0}] {1}" -f $op.Outcome,$op.Message)
        if ($op.Warning) { Add-Log "[WARN] $($op.Warning)" }
        if ($confirmed) {
            $message = if ($job -eq 'Low') {
                LocalText '本次复测的两次电压读数均符合省电模式。' 'Two post-switch readings matched Low SoC.'
            } else {
                LocalText '本次复测的两次电压读数均符合性能模式。' 'Two post-switch readings matched Full AC.'
            }
        } else {
            $color=if ($op.Acknowledged) { '#FBBF24' } else { '#FCA5A5' }
            $message=Format-DrIssue $op $script:Lang
        }
    } elseif ($job -eq 'Install') {
        $message=if ($script:Task.Kind -eq 'Disabled') {
            LocalText '任务已更新，仍保持禁用。' 'Task updated. It remains disabled.'
        } else { LocalText '已安装并核对自动任务。' 'Auto-task installed and checked.' }
    } elseif ($job -eq 'Remove') {
        $r=$Data.Removal
        $message=(LocalText '任务 / 恢复 / 清理' 'Task / Restore / Cleanup') + " · $($r.Task) / $($r.Restore) / $($r.Cleanup)"
        if (-not $r.Success) { $message='[ERROR] '+$message; $color='#FCA5A5' }
    } elseif ($job -in @('Check','EnableAC')) {
        if (-not $script:IsEligible) {
            $color='#FCA5A5'
            $script:HintKind='Blocked'
        } elseif ($Data.Reading.Error) {
            $color='#FBBF24'
            $script:HintKind='NoTelemetry'
        } else {
            $color='#BAC8D9'
            $script:HintKind='Ready'
        }
        $message=Get-DrHintText $script:HintKind
    }
    if ($message) {
        Set-DrHint $message $color
        Add-Log $message
    }
    Update-ActionButtonStates
}

function Request-DrManualOverride {
    if ($script:Work -or $script:DialogOpen -or $script:Preflight.ManualOverride -or
        $script:Preflight.Form.Kind -notin @('Unknown','NonLaptop','Conflict')) { return }
    $script:DialogOpen=$true
    try {
        $choice=[Windows.MessageBox]::Show($win,(T 'ConfirmOverride'),'DragonRange LowSoC','YesNo','Warning','No')
        if ($choice -eq 'Yes') { Start-DrWork -Name Check -ManualOverride $true }
    } finally { $script:DialogOpen=$false }
}

function Start-DrWork([string]$Name,[bool]$Restore=$false,[bool]$ManualOverride=$false) {
    if ($script:Work) {
        if ($script:Work.Name -eq 'Refresh' -and $Name -ne 'Refresh' -and -not $script:Pending -and -not $script:CloseAfterWork) {
            $script:Pending = @{Name=$Name; Restore=$Restore; ManualOverride=$ManualOverride}
            Update-ActionButtonStates
        }
        return
    }
    if ($script:CloseAfterWork) { return }
    if ($Name -in @('Low','Full','Install','Refresh') -and -not $script:IsEligible) { return }
    if ($Name -eq 'Install' -and (-not $script:ManualLowVerified -or $script:Preflight.ManualOverride)) { return }
    if ($Name -in @('Low','Full')) { $ManualOverride=[bool]$script:Preflight.ManualOverride }
    if ($Name -in @('Check','EnableAC','Low','Full','Remove')) {
        if ($Name -in @('Check','EnableAC')) {
            $script:IsEligible=$false
            $script:WorkerFault=''
            $script:Preflight=$null
            $script:ManualResults=@{}
            $script:ReportIdentity=''
            Set-DrCheckDetails $false
            Show-DrChecks $null
        }
        Update-TelemetryUI $null
    }
    if ($Name -ne 'Refresh') {
        $script:LastSwitch=$null
        if ($Name -in @('Low','Full')) {
            Show-DrChecks $script:Preflight
            Set-DrCheckDetails $false
            Set-DrHint (T 'SwitchingWait') '#38BDF8'
        }
        else { Set-DrHint (LocalText '正在处理，请稍候…' 'Working…') '#38BDF8' }
    }
    $pipeline = [PowerShell]::Create()
    try {
        [void]$pipeline.AddCommand($script:WorkerFile).AddParameter('Job',$Name).AddParameter('Restore',$Restore)
        if ($Name -eq 'Refresh') { [void]$pipeline.AddParameter('ExpectedPm',$script:Preflight.Probe.PmVer) }
        if ($ManualOverride) { [void]$pipeline.AddParameter('ManualOverride',$true) }
        if ($Name -eq 'Install') { [void]$pipeline.AddParameter('ConfirmManualTest',$true) }
        $script:Work = @{Name=$Name; Pipeline=$pipeline; Handle=$pipeline.BeginInvoke()}
    } catch {
        $pipeline.Dispose()
        $script:Work=$null
        Set-DrWorkerFailure $Name $_.Exception.GetBaseException().Message
    }
    Update-ActionButtonStates
}

function Receive-DrWork {
    $w=$script:Work
    if (-not $w -or -not $w.Handle.IsCompleted) { return }
    $script:Work=$null
    try {
        $output=$w.Pipeline.EndInvoke($w.Handle)
        if ($output.Count -ne 1 -or $output[0].Job -ne $w.Name) {
            throw "Worker returned unexpected results. $($w.Pipeline.Streams.Error -join ' ')"
        }
        Complete-DrWork $output[0]
    } catch {
        Set-DrWorkerFailure $w.Name $_.Exception.GetBaseException().Message
    } finally { $w.Pipeline.Dispose() }
    if ($script:CloseAfterWork) { $win.Close(); return }
    if ($script:Pending) {
        $next=$script:Pending
        $script:Pending=$null
        Start-DrWork @next
        Update-ActionButtonStates
    }
}

function Get-DrReport {
    $lines = @('=== DragonRange LowSoC v1.0.1 ===',
        "Model: $($script:Preflight.Model) | BIOS: $($script:Preflight.Bios)",
        (Format-DrForm $script:Preflight.Form),
        "Task: $($script:Task.Kind) $($script:Task.Details) | Power: $script:Power | Adapter: $($script:Preflight.Adapter)")
    foreach ($key in $script:CheckResults.Keys) { $lines += "[$key] $($script:CheckResults[$key])" }
    if ($script:IsEligible -and $script:LastReading.Pm) {
        $lines += 'Last valid sample (UTC) ' + $script:LastReading.At.ToString('o') + ' | ' + (Format-DrReading $script:LastReading)
    } else { $lines += 'Telemetry unavailable' }
    return ($lines + @((Get-DrCompatibilityReport),'--- Activity ---',$ctrl['TxtLog'].Text.Trim())) -join [Environment]::NewLine
}

# The short report only contains manually requested switches made in this window.
# No log text, service list, machine ID, paths or clipboard access during collection.
function Get-DrCompatibilityHeader {
    $c=$script:Preflight
    $p=$c.Probe
    $chip=if ($p) { 'CodeName={0} SMU=0x{1:X8} PM=0x{2:X6}' -f $p.CodeName,$p.SmuVer,$p.PmVer }
          else { 'Silicon=NotProbed' }
    $machine=("CPU=$($c.Cpu) | Model=$($c.Model) | BIOS=$($c.Bios)" -replace '[\r\n\t]+',' ')
    $policy=if ($c.ManualOverride) { 'ManualOverride' } else { 'Standard' }
    return (@("DragonRange-LowSoC v1.0.1 | Manual | Policy=$policy", $machine, (Format-DrForm $c.Form), $chip) -join [Environment]::NewLine)
}

function Save-DrManualResult($Data) {
    $op=$Data.Operation
    if (-not $op -or $op.Target -notin @('Low','Full')) { return }
    $identity=Get-DrCompatibilityHeader
    if ($script:ReportIdentity -ne $identity) {
        $script:ManualResults=@{}
        $script:ReportIdentity=$identity
    }
    $reply=if ($null -eq $op.Response) { '-' } else { '0x{0:X8}' -f $op.Response }
    $ack=if ($op.Acknowledged -and $op.Response -eq 1) { 'Yes' }
         elseif ($op.Stage -notin @('Send','Verify')) { 'NotSent' }
         elseif ($null -eq $op.Response -or $op.Response -eq 0 -or $op.Response -eq [uint32]::MaxValue) { 'Unknown' }
         else { 'NonOK' }
    $before=if ($op.Before.Pm) { $op.Before.Pm.SocV.ToString('F3',[Globalization.CultureInfo]::InvariantCulture) } else { '?' }
    $after=if ($op.Samples.Count) { $op.Samples -join ',' } else { '-' }
    $transition='?'
    if ($ack -eq 'Yes' -and $op.Outcome -eq 'Confirmed' -and $op.Before.Mode -in @('Low','Full')) {
        $transition="$($op.Before.Mode)->$($op.Target)"
    }
    $issue=if ($op.Issue) { $op.Issue } else { '-' }
    $script:ManualResults[$op.Target]=('Ack={0} Reply={1} Result={2} BeforeV={3} SamplesV={4} Estimated={5} Power={6}->{7} Issue={8}' -f
        $ack,$reply,$op.Outcome,$before,$after,$transition,$Data.PowerBefore,$Data.Power,$issue)
}

function Get-DrCompatibilityReport {
    $header=Get-DrCompatibilityHeader
    $lines=@($header)
    foreach ($mode in 'Low','Full') {
        $record=if ($script:ReportIdentity -eq $header -and $script:ManualResults[$mode]) {
            $script:ManualResults[$mode]
        } else { 'NotTested' }
        $lines+="$mode | $record"
    }
    return ($lines -join [Environment]::NewLine)
}

function Write-DrSelfTestReport([string]$Path,[string[]]$Report) {
    $exists = Test-DrOutputFile $Path
    # Close the reader before the atomic replacement, including on PowerShell 5.1.
    if ($exists -and [IO.FileInfo]::new($Path).Length -and
        ([IO.File]::ReadAllLines($Path))[0] -cne $Report[0]) {
        throw 'Existing file is not a self-test report. Choose a new filename.'
    }
    Write-DrTextFile $Path $Report $exists
}

# Bind controls only after all UI functions have been defined.
$ctrl['BtnLang'].Add_Click({
    $script:Lang = if ($script:Lang -eq 'zh') { 'en' } else { 'zh' }
    Apply-StaticLabels
    Show-DrChecks $script:Preflight
    Update-TelemetryUI $script:LastReading
    if ($script:LastSwitch.Issue) {
        $color=if ($script:LastSwitch.Acknowledged) { '#FBBF24' } else { '#FCA5A5' }
        Set-DrHint (Format-DrIssue $script:LastSwitch $script:Lang) $color
    } elseif ($script:HintKind) {
        $color=switch ($script:HintKind) { 'Ready' { '#BAC8D9' } 'Blocked' { '#FCA5A5' } default { '#FBBF24' } }
        Set-DrHint (Get-DrHintText $script:HintKind) $color
    } elseif ($script:WorkerFault) { Set-DrHint "[ERROR] $script:WorkerFault" '#FCA5A5' }
    elseif ($script:LastSwitch.Outcome -eq 'Confirmed') {
        $label = T "Mode$($script:LastSwitch.Target)"
        Set-DrHint (LocalText "上次复测通过 · $label" "Last verification passed · $label") '#6EE7B7'
    }
    Update-ActionButtonStates
})
$ctrl['BtnChecks'].Add_Click({ Set-DrCheckDetails ($ctrl['CheckDetails'].Visibility -ne 'Visible') })
$ctrl['BtnRecheck'].Add_Click({ Start-DrWork Check })
$ctrl['BtnLow'].Add_Click({ Start-DrWork Low })
$ctrl['BtnFull'].Add_Click({ Start-DrWork Full })
$ctrl['BtnInstallTask'].Add_Click({
    if (-not $script:ManualLowVerified) { return }
    $script:DialogOpen=$true
    try {
        $prompt=T 'ConfirmInstall'
        if ($script:Task.Kind -eq 'Disabled') {
            $prompt=LocalText '请确认手动省电测试稳定。更新文件和任务后仍保持禁用，继续更新？' 'Was the manual Low test stable? Update files and keep the task disabled?'
        }
        $choice=[Windows.MessageBox]::Show($win,$prompt,'DragonRange LowSoC','YesNo','Question','No')
        if ($choice -eq 'Yes') { Start-DrWork Install }
    } finally { $script:DialogOpen=$false }
})
$ctrl['BtnUninstall'].Add_Click({
    $script:DialogOpen=$true
    try {
        if ($script:IsEligible -and -not $script:Preflight.ManualOverride) {
            $choice=[Windows.MessageBox]::Show($win,(T 'ConfirmUninst'),'DragonRange LowSoC','YesNoCancel','Warning','Cancel')
            if ($choice -ne 'Cancel') { Start-DrWork Remove ($choice -eq 'Yes') }
        } else {
            $prompt=LocalText '仅移除本工具的任务和运行文件？本次不会切换硬件模式。' 'Remove this task and its runtime files only? Hardware mode will remain unchanged.'
            if ([Windows.MessageBox]::Show($win,$prompt,'DragonRange LowSoC','YesNo','Warning','No') -eq 'Yes') { Start-DrWork Remove }
        }
    } finally { $script:DialogOpen=$false }
})
$ctrl['BtnCopyCompat'].Add_Click({
    try { [Windows.Clipboard]::SetDataObject((Get-DrCompatibilityReport),$true); Add-Log (T 'CompatCopied') }
    catch { Add-Log ("[ERROR] " + $_.Exception.Message) }
})
$ctrl['BtnCopyDiag'].Add_Click({
    try { [Windows.Clipboard]::SetDataObject((Get-DrReport),$true); Add-Log (T 'CopiedOk') }
    catch { Add-Log ("[ERROR] Clipboard: {0}" -f $_.Exception.Message) }
})
$script:Pending=$null
$pollTimer = [Windows.Threading.DispatcherTimer]::new()
$pollTimer.Interval = [TimeSpan]::FromSeconds(2)
$pollTimer.Add_Tick({
    if (-not $script:Work -and -not $script:DialogOpen -and $ctrl['ChkAutoRefresh'].IsChecked -and $script:IsEligible) {
        Start-DrWork Refresh
    }
})
$dispatchTimer = [Windows.Threading.DispatcherTimer]::new()
$dispatchTimer.Interval=[TimeSpan]::FromMilliseconds(120)
$dispatchTimer.Add_Tick({ Receive-DrWork })
$win.Add_Closing({
    param($sender,$eventArgs)
    if ($script:Work) {
        $eventArgs.Cancel=$true
        $script:CloseAfterWork=$true
        $script:Pending=$null
        $pollTimer.Stop()
        $win.IsEnabled=$false
        Set-DrHint (LocalText '正在等待当前操作结束…' 'Waiting for the active operation to finish…')
        return
    }
    $pollTimer.Stop()
    $dispatchTimer.Stop()
})

Apply-StaticLabels
Update-ActionButtonStates
if ($SelfTestOnly) {
    $data=& $script:WorkerFile -Job Check -SelfTest
    if ($data.Error) { throw $data.Error }
    Complete-DrWork $data
    $report=@('=== GUI SELF-TEST REPORT ===',
        "UI=OK TaskInstalled=$(if ($script:Task.Kind -in @('Unknown','Unrecognized')) { 'Unknown' } else { $script:Task.Owned })",
        "Lang=$script:Lang Eligible=$script:IsEligible Task=$($script:Task.Kind)",
        "BtnLow.IsEnabled=$($ctrl['BtnLow'].IsEnabled) BtnFull.IsEnabled=$($ctrl['BtnFull'].IsEnabled) BtnInstall.IsEnabled=$($ctrl['BtnInstallTask'].IsEnabled)",
        (Get-DrReport))
    foreach ($langKey in 'zh','en') {
        $script:Lang=$langKey
        Apply-StaticLabels
        Show-DrChecks $script:Preflight
        Update-TelemetryUI $data.Reading
        Update-ActionButtonStates
        if ($ctrl['PanelChecks'].Children.Count -ne 7 -or $ctrl['BtnInstallTask'].IsEnabled -or
            $ctrl['BtnLow'].IsEnabled -ne $script:IsEligible) { throw 'GUI self-test failed.' }
        $report += "$langKey · $($win.Title) · $($ctrl['TxtBanner'].Text)"
    }
    if ($SelfTestOut) { Write-DrSelfTestReport $SelfTestOut $report }
    $win.Close()
    exit 0
}
$dispatchTimer.Start()
$pollTimer.Start()
Start-DrWork Check
[void]$win.ShowDialog()
