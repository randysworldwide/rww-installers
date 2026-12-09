#Requires -Version 5.1
<#
Build-OSDCloudUSB-UI.ps1 - the window of the RANDYS OSDCloud USB builder.

Started by Build-OSDCloudUSB.bat (or -Test.bat). It only collects choices and shows progress;
all the real work is in Build-OSDCloudUSB.ps1 (the worker), which this window starts as a
separate, hidden process. The two are connected by nothing but the worker's output file, so a
busy worker can never freeze the window (same design as AppsDeploy).

Layout of this file:
  1. Look            - the three styles (RANDYS, RANDYS Dark, Frutiger Aero) and the Style dropdown's engine
  2. Small dialogs   - Show-Message (OK or Yes/No)
  3. Progress window - Show-Progress: starts the worker, shows its output, offers "another USB"
  4. Main window     - Show-Main: the choices, the Style dropdown, and the Build button that ties it together

Each option is one short label; its explanation is the control's ToolTip (shown on hover),
the same way the Apps Deploy menu does it. Keep tooltips to two or three sentences.

To add an option: add the control (with a ToolTip) to the main window's XAML, read it in $getChoices,
and pass it to the worker as a parameter there. The worker's param() block lists what it accepts.
#>
[CmdletBinding()]
param(
    [switch]$LocalTest       # only changes the window title, so a test copy is never mistaken for the real one
)

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

# The worker's settings and functions (Get-UsbDisks, Get-VendorModules, ...) are reused here
# so the window and the worker can never disagree about what a usable USB drive is.
$WorkerPath = Join-Path $PSScriptRoot 'Build-OSDCloudUSB.ps1'
. $WorkerPath -DefinitionsOnly
$ErrorActionPreference = 'Continue'
$TitleSuffix = $(if ($LocalTest) { '  [LOCAL TEST]' } else { '' })

# The black console window behind this one has nothing to show unless something goes wrong:
# minimise it, and bring it back if this script dies with an error.
function Set-ConsoleWindow {
    param([int]$Show)                                   # 6 = minimise, 9 = restore
    try {
        if (-not ('Rww.ConsoleWindow' -as [type])) {
            Add-Type -Namespace 'Rww' -Name 'ConsoleWindow' -MemberDefinition '[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow(); [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);'
        }
        $h = [Rww.ConsoleWindow]::GetConsoleWindow()
        if ($h -ne [IntPtr]::Zero) { [void][Rww.ConsoleWindow]::ShowWindow($h, $Show) }
    } catch { }
}
Set-ConsoleWindow 6
trap { Set-ConsoleWindow 9; break }

# ============================== 1. LOOK =======================================
# Three looks, the same three as the Apps Deploy menu, chosen with the Style dropdown at the
# bottom-left of the main window and remembered on this computer:
#   RANDYS         (default) the RANDYS internal-tool styleguide: white cards on light gray,
#                  brand-black text, copper primary button, brand-orange accent and focus ring.
#   RANDYS Dark    the styleguide's dark mode (dark brown, never gray or blue-black).
#   Frutiger Aero  the original sky-blue look.
# Every colour and font the windows use comes from the active style's table ($T). No colour is
# written anywhere else in this file, so a new look is one more table here.
# The values are copied from AppsDeploy-UI.ps1 ($script:Themes) - keep the two in step.
$Themes = @{
    'RANDYS' = @{
        Font = 'Mona Sans, Segoe UI'; MonoFont = 'Monaspace Neon, Cascadia Mono, Consolas'
        SkyStops    = @(@('#FFF3F4F6', 0), @('#FFF3F4F6', 1))
        BannerStops = @(@('#FFF26122', 0), @('#FFF26122', 0.07), @('#FFFFFFFF', 0.07), @('#FFFFFFFF', 1))   # brand-orange bar on a white header
        BtnFg = '#FF231F20'; BtnBorder = '#FFD1D5DB'; BtnStops = @('#FFFFFFFF', '#FFFFFFFF', '#FFFFFFFF')
        BtnHoverBorder = '#FFD1D5DB'; BtnHoverTint = '#14231F20'; BtnWeight = 'Medium'
        PrimFg = '#FFFFFFFF'; PrimBorder = '#FF8D5835'; PrimStops = @('#FF8D5835', '#FF8D5835', '#FF8D5835'); PrimWeight = 'Medium'
        Focus = '#FFF26122'; Radius = '6'
        HeaderText = '#FF231F20'; HeaderSub = '#FF374151'
        Text = '#FF231F20'; TextStrong = '#FF231F20'; Muted = '#FF4B5563'; Faint = '#FF6B7280'
        CardBg = '#FFFFFFFF'; CardBorder = '#FFE5E7EB'; CardRadius = '6'; FooterBg = '#FFFFFFFF'
        LogBg = '#FF231F20'; LogBorder = '#FF423D3C'
        LogInfo = '#FFF1EEEC'; LogWarn = '#FFFCD34D'; LogError = '#FFF87171'; LogSuccess = '#FF4ADE80'; LogCmd = '#FF93C5FD'; LogDim = '#FFA8A19E'
        Danger = '#FFB91C1C'; Good = '#FF15803D'; Amber = '#FFB45309'
    }
    'RANDYS Dark' = @{
        Font = 'Mona Sans, Segoe UI'; MonoFont = 'Monaspace Neon, Cascadia Mono, Consolas'
        SkyStops    = @(@('#FF1B1919', 0), @('#FF1B1919', 1))
        BannerStops = @(@('#FFF26122', 0), @('#FFF26122', 0.07), @('#FF231F20', 0.07), @('#FF231F20', 1))
        BtnFg = '#FFF1EEEC'; BtnBorder = '#FF57514F'; BtnStops = @('#FF2B2727', '#FF2B2727', '#FF2B2727')
        BtnHoverBorder = '#FF57514F'; BtnHoverTint = '#14FFFFFF'; BtnWeight = 'Medium'
        PrimFg = '#FFE8DDD4'; PrimBorder = '#FF795034'; PrimStops = @('#FF795034', '#FF795034', '#FF795034'); PrimWeight = 'Medium'
        Focus = '#FFF26122'; Radius = '6'
        HeaderText = '#FFF1EEEC'; HeaderSub = '#FFD3CECB'
        Text = '#FFF1EEEC'; TextStrong = '#FFF1EEEC'; Muted = '#FFBCB6B3'; Faint = '#FFA8A19E'
        CardBg = '#FF2B2727'; CardBorder = '#FF423D3C'; CardRadius = '6'; FooterBg = '#FF231F20'
        LogBg = '#FF1B1919'; LogBorder = '#FF423D3C'
        LogInfo = '#FFF1EEEC'; LogWarn = '#FFFCD34D'; LogError = '#FFF87171'; LogSuccess = '#FF4ADE80'; LogCmd = '#FF93C5FD'; LogDim = '#FFA8A19E'
        Danger = '#FFFCA5A5'; Good = '#FF86EFAC'; Amber = '#FFFCD34D'
    }
    'Frutiger Aero' = @{
        Font = 'Segoe UI'; MonoFont = 'Consolas'
        SkyStops    = @(@('#FFEAF6FF', 0), @('#FFCFE9FB', 0.45), @('#FFB7DDF6', 1))
        BannerStops = @(@('#FF6FBDEB', 0), @('#FF2E8BCB', 0.5), @('#FF1C6FAE', 1))
        BtnFg = '#FF0B3B5E'; BtnBorder = '#FF5A9FD0'; BtnStops = @('#FFF4FBFF', '#FFD3ECFB', '#FFA9D8F3')
        BtnHoverBorder = '#FF2E8BCB'; BtnHoverTint = '#00FFFFFF'; BtnWeight = 'Normal'
        PrimFg = '#FF0B3B5E'; PrimBorder = '#FF5A9FD0'; PrimStops = @('#FFF4FBFF', '#FFD3ECFB', '#FFA9D8F3'); PrimWeight = 'SemiBold'
        Focus = '#FF2E8BCB'; Radius = '6'
        HeaderText = '#FFFFFFFF'; HeaderSub = '#FFE6F4FF'
        Text = '#FF10324C'; TextStrong = '#FF0B3B5E'; Muted = '#FF1C6FAE'; Faint = '#FF7A8FA3'
        CardBg = '#D8FFFFFF'; CardBorder = '#FF9CC9E8'; CardRadius = '8'; FooterBg = '#80FFFFFF'
        LogBg = '#FF0C1B26'; LogBorder = '#FF2E4A5E'
        LogInfo = '#FFE8EEF2'; LogWarn = '#FFFFB347'; LogError = '#FFFF6B6B'; LogSuccess = '#FF6FE89B'; LogCmd = '#FF7FC8F8'; LogDim = '#FF8A9BA8'
        Danger = '#FFC62828'; Good = '#FF2E7D32'; Amber = '#FFB26A00'
    }
}
$ThemeOrder = @('RANDYS', 'RANDYS Dark', 'Frutiger Aero')
$ThemeFile  = Join-Path $Settings.WorkRoot 'style.txt'
$XmlNs = 'xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"'

# Makes one style active: $T becomes its table and $Look (the resource block every window
# starts with) is rebuilt from it. -Save remembers the choice for the next run on this computer.
function Set-UiTheme {
    param([string]$Name, [switch]$Save)
    if (-not $Themes.ContainsKey($Name)) { $Name = $ThemeOrder[0] }
    $script:ThemeName = $Name
    $script:T = $Themes[$Name]
    $t = $script:T
    $stops = { param($list) (@($list) | ForEach-Object { '<GradientStop Color="{0}" Offset="{1}"/>' -f $_[0], $_[1] }) -join '' }
    $button = {
        param($key, $fg, $border, $three, $weight)
        @"
        <Style x:Key="$key" TargetType="Button">
            <Setter Property="Foreground" Value="$fg"/>
            <Setter Property="FontFamily" Value="$($t.Font)"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="FontWeight" Value="$weight"/>
            <Setter Property="Padding" Value="18,6"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Grid>
                            <Border x:Name="bg" CornerRadius="$($t.Radius)" BorderThickness="1" BorderBrush="$border">
                                <Border.Background>
                                    <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
                                        <GradientStop Color="$($three[0])" Offset="0"/>
                                        <GradientStop Color="$($three[1])" Offset="0.5"/>
                                        <GradientStop Color="$($three[2])" Offset="1"/>
                                    </LinearGradientBrush>
                                </Border.Background>
                            </Border>
                            <Border x:Name="hov" CornerRadius="$($t.Radius)" Background="$($t.BtnHoverTint)" Visibility="Collapsed" IsHitTestVisible="False"/>
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" Margin="{TemplateBinding Padding}"/>
                        </Grid>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="bg" Property="BorderBrush" Value="$($t.BtnHoverBorder)"/>
                                <Setter TargetName="hov" Property="Visibility" Value="Visible"/>
                            </Trigger>
                            <Trigger Property="IsKeyboardFocused" Value="True">
                                <Setter TargetName="bg" Property="BorderBrush" Value="$($t.Focus)"/>
                                <Setter TargetName="bg" Property="BorderThickness" Value="2"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter Property="Opacity" Value="0.5"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
"@
    }
    $option = {
        param($type)                                    # CheckBox and RadioButton share one look
        @"
        <Style TargetType="$type">
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="Foreground" Value="$($t.Text)"/>
            <Setter Property="Margin" Value="0,5,0,0"/>
            <Setter Property="ToolTipService.ShowDuration" Value="30000"/>
            <Setter Property="ToolTipService.ShowOnDisabled" Value="True"/>
        </Style>
"@
    }
    $script:Look = @"
    <Window.Resources>
        <LinearGradientBrush x:Key="Sky" StartPoint="0,0" EndPoint="0,1">$(& $stops $t.SkyStops)</LinearGradientBrush>
        <LinearGradientBrush x:Key="Banner" StartPoint="0,0" EndPoint="0,1">$(& $stops $t.BannerStops)</LinearGradientBrush>
$(& $button 'Btn' $t.BtnFg $t.BtnBorder $t.BtnStops $t.BtnWeight)
$(& $button 'BtnMain' $t.PrimFg $t.PrimBorder $t.PrimStops $t.PrimWeight)
        <Style x:Key="Card" TargetType="Border">
            <Setter Property="Background" Value="$($t.CardBg)"/>
            <Setter Property="BorderBrush" Value="$($t.CardBorder)"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="CornerRadius" Value="$($t.CardRadius)"/>
            <Setter Property="Padding" Value="14,10,14,12"/>
            <Setter Property="Margin" Value="0,0,0,10"/>
        </Style>
        <Style x:Key="CardTitle" TargetType="TextBlock">
            <Setter Property="FontSize" Value="14"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Foreground" Value="$($t.TextStrong)"/>
            <Setter Property="Margin" Value="0,0,0,6"/>
        </Style>
        <Style x:Key="Note" TargetType="TextBlock">
            <Setter Property="FontSize" Value="11.5"/>
            <Setter Property="Foreground" Value="$($t.Muted)"/>
            <Setter Property="TextWrapping" Value="Wrap"/>
            <Setter Property="Margin" Value="20,1,0,7"/>
        </Style>
        <!-- Options explain themselves in a tooltip (hover), like the Apps Deploy menu. -->
        <Style TargetType="ToolTip">
            <Setter Property="MaxWidth" Value="380"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="Background" Value="$($t.CardBg -replace '^#..', '#FF')"/>
            <Setter Property="Foreground" Value="$($t.Text)"/>
            <Setter Property="BorderBrush" Value="$($t.CardBorder)"/>
            <Setter Property="ContentTemplate">
                <Setter.Value>
                    <DataTemplate><TextBlock Text="{Binding}" TextWrapping="Wrap"/></DataTemplate>
                </Setter.Value>
            </Setter>
        </Style>
$(& $option 'CheckBox')
$(& $option 'RadioButton')
        <!-- One USB drive in the list. The chosen one gets the accent-colour frame. -->
        <Style TargetType="ListBoxItem">
            <Setter Property="Foreground" Value="$($t.Text)"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ListBoxItem">
                        <Border x:Name="row" CornerRadius="4" BorderThickness="2" BorderBrush="Transparent" Background="Transparent" Padding="2" Margin="1">
                            <ContentPresenter/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="row" Property="Background" Value="$($t.BtnHoverTint)"/>
                            </Trigger>
                            <Trigger Property="IsSelected" Value="True">
                                <Setter TargetName="row" Property="BorderBrush" Value="$($t.Focus)"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter Property="Opacity" Value="0.6"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>
"@
    if ($Save) {
        try {
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $ThemeFile) | Out-Null
            Set-Content -LiteralPath $ThemeFile -Value $Name -Encoding ASCII
        } catch { }
    }
}

# Start on the style last chosen here; failing that the one chosen in the Apps Deploy menu on
# this computer; failing that RANDYS.
$savedTheme = ''
foreach ($file in $ThemeFile, (Join-Path $env:ProgramData 'RWW\AppsDeploy\style.txt')) {
    try { if (-not $savedTheme -and (Test-Path -LiteralPath $file)) { $savedTheme = ([string](Get-Content -LiteralPath $file -TotalCount 1)).Trim() } } catch { }
}
Set-UiTheme -Name $savedTheme

function New-Brush { param([string]$Hex) New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString($Hex)) }

# The official RANDYS favicon (favicon-32x32.png from the styleguide, unchanged, base64):
# every window's title-bar and taskbar icon. Same picture as the Apps Deploy menu.
$RandysIconB64 = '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'

# Every window is made here, so every window gets the icon.
function New-Window {
    param([string]$Xaml)
    $w = [Windows.Markup.XamlReader]::Parse($Xaml)
    try {
        $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit()
        $bmp.StreamSource = New-Object System.IO.MemoryStream (, [Convert]::FromBase64String($RandysIconB64))
        $bmp.CacheOption = 'OnLoad'
        $bmp.EndInit()
        $w.Icon = $bmp
    } catch { }
    return $w
}

# ============================== 2. SMALL DIALOGS ==============================
# Returns $true for OK / Yes. With -YesNo the safe answer (No) is the default button.
function Show-Message {
    param([string]$Title, [string]$Text, [switch]$YesNo, [string]$YesText = 'Yes', [string]$NoText = 'No', $Owner)
    $xaml = @"
<Window $XmlNs Title="RANDYS OSDCloud USB" SizeToContent="Height" Width="500" ResizeMode="NoResize"
        WindowStartupLocation="CenterOwner" FontFamily="$($T.Font)" ShowInTaskbar="False">
$Look
    <Border Background="{StaticResource Sky}">
        <StackPanel>
            <Border Background="{StaticResource Banner}" Padding="18,12,18,10" BorderThickness="0,0,0,1" BorderBrush="$($T.CardBorder)">
                <TextBlock x:Name="TitleText" Foreground="$($T.HeaderText)" FontSize="15" FontWeight="SemiBold" TextWrapping="Wrap"/>
            </Border>
            <TextBlock x:Name="BodyText" Margin="18,14,18,6" TextWrapping="Wrap" FontSize="13" Foreground="$($T.Text)"/>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="18,10,18,14">
                <Button x:Name="BtnYes" Style="{StaticResource BtnMain}" MinWidth="90" Margin="0,0,10,0"/>
                <Button x:Name="BtnNo" Style="{StaticResource Btn}" MinWidth="90" IsCancel="True"/>
            </StackPanel>
        </StackPanel>
    </Border>
</Window>
"@
    $dlg = New-Window $xaml
    if ($Owner) { $dlg.Owner = $Owner } else { $dlg.WindowStartupLocation = 'CenterScreen' }
    $dlg.FindName('TitleText').Text = $Title
    $dlg.FindName('BodyText').Text = $Text
    $yes = $dlg.FindName('BtnYes'); $no = $dlg.FindName('BtnNo')
    $answer = @{ Yes = $false }
    if ($YesNo) { $yes.Content = $YesText; $no.Content = $NoText; $no.IsDefault = $true }
    else { $yes.Content = 'OK'; $yes.IsDefault = $true; $no.Visibility = 'Collapsed' }
    $yes.Add_Click({ $answer.Yes = $true; $dlg.Close() })
    $no.Add_Click({ $dlg.Close() })
    [void]$dlg.ShowDialog()
    return $answer.Yes
}

# ============================== 3. PROGRESS WINDOW ============================
# Starts the worker with $WorkerArgs, shows its output until it ends.
# Returns 'again' (back to the choices) or 'close'.
function Show-Progress {
    param([string]$WorkerArgs, [string]$What, $Owner)

    $logDir = "$($Settings.WorkRoot)\Logs"
    New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    $logFile = "$logDir\Build-$(Get-Date -Format 'yyyyMMdd-HHmmss').log"

    $xaml = @"
<Window $XmlNs Title="RANDYS OSDCloud USB - Working" Width="960" Height="620" MinWidth="620" MinHeight="400"
        WindowStartupLocation="CenterOwner" FontFamily="$($T.Font)">
$Look
    <Border Background="{StaticResource Sky}">
        <Grid>
            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>
            <Border Grid.Row="0" Background="{StaticResource Banner}" Padding="20,14,20,12" BorderThickness="0,0,0,1" BorderBrush="$($T.CardBorder)">
                <StackPanel>
                    <TextBlock x:Name="HeaderText" Text="Starting..." Foreground="$($T.HeaderText)" FontSize="17" FontWeight="SemiBold"/>
                    <TextBlock x:Name="SubText" Foreground="$($T.HeaderSub)" FontSize="12" Margin="0,2,0,0" TextWrapping="Wrap"/>
                </StackPanel>
            </Border>
            <Border Grid.Row="1" Margin="12,10,12,4" CornerRadius="$($T.CardRadius)" Background="$($T.LogBg)" BorderBrush="$($T.LogBorder)" BorderThickness="1" Padding="6">
                <RichTextBox x:Name="LogBox" IsReadOnly="True" Background="Transparent" BorderThickness="0"
                             VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled"
                             FontFamily="$($T.MonoFont)" FontSize="12.5" Foreground="$($T.LogInfo)" IsUndoEnabled="False"/>
            </Border>
            <Grid Grid.Row="2" Margin="14,8">
                <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                <StackPanel Grid.Column="0" VerticalAlignment="Center">
                    <ProgressBar x:Name="Busy" IsIndeterminate="True" Height="6" Width="220" HorizontalAlignment="Left" Margin="0,0,0,4" Foreground="$($T.Focus)" Background="$($T.CardBorder)" BorderThickness="0"/>
                    <TextBlock x:Name="StatusText" FontSize="12" Foreground="$($T.Muted)" TextWrapping="Wrap"/>
                </StackPanel>
                <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                    <Button x:Name="BtnLog" Style="{StaticResource Btn}" Content="Open log file" Margin="0,0,10,0"/>
                    <Button x:Name="BtnAgain" Style="{StaticResource BtnMain}" Content="Build another USB" Margin="0,0,10,0" Visibility="Collapsed"/>
                    <Button x:Name="BtnClose" Style="{StaticResource Btn}" Content="Cancel"/>
                </StackPanel>
            </Grid>
        </Grid>
    </Border>
</Window>
"@
    $win = New-Window $xaml
    $win.Title += $TitleSuffix
    if ($Owner) { $win.Owner = $Owner }
    $header = $win.FindName('HeaderText'); $sub = $win.FindName('SubText'); $status = $win.FindName('StatusText')
    $busy = $win.FindName('Busy'); $logBox = $win.FindName('LogBox')
    $btnLog = $win.FindName('BtnLog'); $btnAgain = $win.FindName('BtnAgain'); $btnClose = $win.FindName('BtnClose')
    $sub.Text = $What

    $para = New-Object System.Windows.Documents.Paragraph
    $para.Margin = '0'; $para.LineHeight = 17
    $doc = New-Object System.Windows.Documents.FlowDocument
    $doc.Blocks.Add($para)
    $logBox.Document = $doc

    $colours = @{
        Plain = New-Brush $T.LogInfo;  Step = New-Brush $T.LogCmd;     Warn = New-Brush $T.LogWarn
        Bad = New-Brush $T.LogError;   Good = New-Brush $T.LogSuccess; Dim = New-Brush $T.LogDim
    }

    # ---- Start the worker: hidden, its own process. cmd.exe sends everything it and the
    #      tools it runs (DISM, robocopy, curl) print into the log file, which we read back.
    $psExe = "$env:windir\System32\WindowsPowerShell\v1.0\powershell.exe"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "$env:windir\System32\cmd.exe"
    $psi.Arguments = "/d /c `"`"$psExe`" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$WorkerPath`" -NoTranscript $WorkerArgs > `"$logFile`" 2>&1`""
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $worker = [System.Diagnostics.Process]::Start($psi)
    $null = $worker.Handle                               # keeps the exit code readable after it ends

    $state = @{ ReadPos = 0; Partial = ''; Finished = $false; Cancelled = $false; Ejected = $false; Outcome = 'close'; Started = Get-Date; LastOutput = Get-Date }
    $encoding = [System.Text.Encoding]::Default
    try { $encoding = [System.Text.Encoding]::GetEncoding([Console]::OutputEncoding.CodePage) } catch { }

    $addLine = {
        param([string]$Line)
        if ($Line.Contains("`r")) { $Line = ($Line -split "`r")[-1] }      # progress bars redraw with a bare CR
        $brush = $colours.Plain; $bold = $false
        if     ($Line -match '^== (.+)')                    { $brush = $colours.Step; $bold = $true; $header.Text = $Matches[1] }
        elseif ($Line -match '^(FAILED|PROBLEM|Stopped here)|^\s+- (missing|.*syntax error)') { $brush = $colours.Bad; $bold = $true }
        elseif ($Line -match '^(Done\.|Ejected\.)')        { $brush = $colours.Good; $bold = $true; if ($Line -match '^Ejected') { $state.Ejected = $true } }
        elseif ($Line -match '^WARNING')                    { $brush = $colours.Warn }
        elseif ($Line -match '^(VERBOSE:|\[\d{4}-|=====|C:\\Users\\|\S+\.inf$|Version\s+:|Date\s+:|ProviderName\s+:)') { $brush = $colours.Dim }
        $run = New-Object System.Windows.Documents.Run($Line)
        $run.Foreground = $brush
        if ($bold) { $run.FontWeight = 'SemiBold' }
        $para.Inlines.Add($run)
        $para.Inlines.Add((New-Object System.Windows.Documents.LineBreak))
    }

    $readLog = {
        try {
            if (-not (Test-Path -LiteralPath $logFile)) { return }
            $fs = [System.IO.File]::Open($logFile, 'Open', 'Read', 'ReadWrite')
            try {
                if ($fs.Length -le $state.ReadPos) { return }
                $fs.Position = $state.ReadPos
                $buf = New-Object byte[] ($fs.Length - $state.ReadPos)
                [void]$fs.Read($buf, 0, $buf.Length)
                $state.ReadPos = $fs.Length
            } finally { $fs.Close() }
            $state.LastOutput = Get-Date
            $parts = ($state.Partial + $encoding.GetString($buf)) -split "`r?`n", -1
            $state.Partial = $parts[-1]                                     # keep an unfinished last line for next time
            for ($i = 0; $i -lt $parts.Count - 1; $i++) { & $addLine $parts[$i] }
            $logBox.ScrollToEnd()
        } catch { }
    }

    $finish = {
        param([string]$Result)                                              # ok | problems | failed | cancelled
        $state.Finished = $true
        $busy.Visibility = 'Collapsed'
        $elapsed = (Get-Date) - $state.Started
        $took = '{0}:{1:00}' -f [int][math]::Floor($elapsed.TotalMinutes), $elapsed.Seconds
        switch ($Result) {
            'ok'        {
                if ($state.Ejected) { $header.Text = 'The USB is ready and ejected.'; $status.Text = "Finished in $took. The USB can be unplugged now." }
                else { $header.Text = 'The USB is ready.'; $status.Text = "Finished in $took. Eject the USB from the system tray before unplugging it." }
            }
            'problems'  { $header.Text = 'Built, but the check found problems (red lines above).'; $status.Text = "Finished in $took. Do not deploy with this USB until they are fixed." }
            'cancelled' { $header.Text = 'Cancelled.'; $status.Text = 'The USB may be half-written: build it again before using it.' }
            default     { $header.Text = 'Stopped with an error (red lines above).'; $status.Text = "Stopped after $took. Nothing is broken: fix the cause and build again." }
        }
        $btnClose.Content = 'Close'
        $btnAgain.Content = $(if ($Result -eq 'ok') { 'Build another USB' } else { 'Back to the options' })
        $btnAgain.Visibility = 'Visible'
    }

    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(300)
    $timer.Add_Tick({
        & $readLog
        if ($state.Finished) { $timer.Stop(); return }
        if ($worker.HasExited) {
            Start-Sleep -Milliseconds 300; & $readLog                       # pick up the last lines
            $timer.Stop()
            $code = $worker.ExitCode
            & $finish $(if ($code -eq 0) { 'ok' } elseif ($code -eq 2) { 'problems' } else { 'failed' })
            return
        }
        $elapsed = (Get-Date) - $state.Started
        $quiet = [int]((Get-Date) - $state.LastOutput).TotalSeconds
        $note = $(if ($quiet -ge 90) { "   |   no new output for $([int][math]::Floor($quiet / 60)) min $($quiet % 60) s (long steps are normal)" } else { '' })
        $status.Text = ('Working - {0}:{1:00} elapsed{2}' -f [int][math]::Floor($elapsed.TotalMinutes), $elapsed.Seconds, $note)
    })

    $cancel = {
        # Returns $true if the worker was stopped.
        $sure = Show-Message -Owner $win -YesNo -YesText 'Stop the build' -NoText 'Keep going' -Title 'Stop the build?' `
            -Text "Stopping now can leave the USB half-written (build it again before using it). If the boot environment was being built, the next run rebuilds it from the start."
        if (-not $sure -or $state.Finished) { return $false }
        & "$env:windir\System32\taskkill.exe" /PID $worker.Id /T /F 2>&1 | Out-Null
        $state.Cancelled = $true
        & $readLog
        & $addLine 'FAILED: cancelled by the user.'
        $timer.Stop()
        & $finish 'cancelled'
        return $true
    }

    $btnLog.Add_Click({ Start-Process notepad.exe -ArgumentList "`"$logFile`"" })
    $btnAgain.Add_Click({ $state.Outcome = 'again'; $win.Close() })
    $btnClose.Add_Click({ if ($state.Finished) { $win.Close() } else { [void](& $cancel) } })
    $win.Add_Closing({
        param($s, $e)
        if (-not $state.Finished) { [void](& $cancel); $e.Cancel = $true }  # stay open so the result can be read
    })

    $timer.Start()
    [void]$win.ShowDialog()
    $timer.Stop()
    return $state.Outcome
}

# ============================== 4. MAIN WINDOW ================================
# Draws the main window and stays in it until it is closed.
# $Carry is only given when the Style dropdown redraws the window: it holds the choices and the
# place on screen of the window being replaced, so a change of style looks like a repaint.
function Show-Main {
    param($Carry)

    $mainXaml = @"
<Window $XmlNs Title="RANDYS OSDCloud USB Builder" Width="720" SizeToContent="Height" MinWidth="620" MaxHeight="900"
        WindowStartupLocation="CenterScreen" FontFamily="$($T.Font)">
$Look
    <Border Background="{StaticResource Sky}">
        <Grid>
            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>

            <Border Grid.Row="0" Background="{StaticResource Banner}" Padding="22,16,22,14" BorderThickness="0,0,0,1" BorderBrush="$($T.CardBorder)">
                <StackPanel>
                    <TextBlock Text="RANDYS OSDCloud USB Builder" Foreground="$($T.HeaderText)" FontSize="21" FontWeight="SemiBold"/>
                    <TextBlock x:Name="VersionText" Foreground="$($T.HeaderSub)" FontSize="12.5" Margin="0,3,0,0" TextWrapping="Wrap"/>
                </StackPanel>
            </Border>

            <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" Padding="14,12,14,0">
                <StackPanel>

                    <Border Style="{StaticResource Card}">
                        <StackPanel>
                            <Grid>
                                <TextBlock Style="{StaticResource CardTitle}" Text="1.  Which USB drive?"/>
                                <Button x:Name="BtnRescan" Style="{StaticResource Btn}" Content="Rescan" ToolTip="Look again for USB drives." Padding="12,3" FontSize="12" HorizontalAlignment="Right" VerticalAlignment="Top"/>
                            </Grid>
                            <ListBox x:Name="DiskList" AutomationProperties.Name="USB drive" MinHeight="70" MaxHeight="270" ScrollViewer.HorizontalScrollBarVisibility="Disabled" BorderBrush="$($T.CardBorder)" Background="Transparent" Foreground="$($T.Text)"/>
                            <TextBlock x:Name="DiskHint" Style="{StaticResource Note}" Margin="0,5,0,4" Visibility="Collapsed"/>
                            <RadioButton x:Name="RbUpdate" GroupName="Mode" Content="Update it"
                                         ToolTip="Replaces the boot files, scripts and installers. Keeps the Windows images cached on the USB. Takes a few minutes."/>
                            <RadioButton x:Name="RbWipe" GroupName="Mode" Content="Erase it and build from scratch"
                                         ToolTip="Deletes everything on the drive. For a new or repurposed USB."/>
                        </StackPanel>
                    </Border>

                    <Border Style="{StaticResource Card}">
                        <StackPanel>
                            <TextBlock Style="{StaticResource CardTitle}" Text="2.  What goes on it?"/>
                            <StackPanel x:Name="VendorPanel"/>
                            <CheckBox x:Name="CbApps" Content="Apps Deploy menu" IsChecked="True"
                                      ToolTip="Puts AppsDeploy.bat on the Administrator's desktop after a deployment, and in 'Application Deployment' on the USB. It downloads the current menu each time it runs."/>
                            <CheckBox x:Name="CbWiFi" Content="Wi-Fi in the boot environment  (not yet proven)"
                                      ToolTip="For computers with no Ethernet port. Adds Intel's current Wi-Fi driver and builds the boot environment from this PC's recovery image (about 15 minutes longer, once). Wired Ethernet is the tested way."/>
                        </StackPanel>
                    </Border>

                    <Border Style="{StaticResource Card}">
                        <StackPanel>
                            <TextBlock Style="{StaticResource CardTitle}" Text="3.  This PC"/>
                            <CheckBox x:Name="CbEject" Content="Eject the USB when it is finished" IsChecked="True"
                                      ToolTip="The USB can be pulled out as soon as the build finishes. Untick to keep it connected."/>
                            <CheckBox x:Name="CbRebuild" Content="Build a fresh boot environment"/>
                            <CheckBox x:Name="CbCleanup" Content="Remove the saved build files from this PC afterwards"
                                      ToolTip="Frees about 3 GB. The next build on this PC then takes 20-40 minutes again, so leave it unticked if more USBs will follow."/>
                        </StackPanel>
                    </Border>

                </StackPanel>
            </ScrollViewer>

            <TextBlock Grid.Row="2" x:Name="Summary" FontSize="12.5" TextWrapping="Wrap" Margin="16,0,16,10"/>

            <Border Grid.Row="3" BorderThickness="0,1,0,0" BorderBrush="$($T.CardBorder)" Padding="14,10" Background="$($T.FooterBg)">
                <Grid>
                    <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                    <StackPanel Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
                        <TextBlock Text="Style:" FontSize="11.5" Foreground="$($T.Faint)" VerticalAlignment="Center" Margin="0,0,6,0"/>
                        <ComboBox x:Name="StyleCombo" AutomationProperties.Name="Style" Width="118" FontSize="11.5" VerticalAlignment="Center"
                                  ToolTip="The look of these windows. RANDYS and RANDYS Dark are the company style in light and dark; Frutiger Aero is the original blue look. The choice is remembered on this computer."/>
                    </StackPanel>
                    <Button Grid.Column="2" x:Name="BtnExit" Style="{StaticResource Btn}" Content="Close" MinWidth="100" Margin="0,0,10,0"/>
                    <Button Grid.Column="3" x:Name="BtnBuild" Style="{StaticResource BtnMain}" Content="Build USB" MinWidth="130"/>
                </Grid>
            </Border>
        </Grid>
    </Border>
</Window>
"@
    $main = New-Window $mainXaml
    $main.Title += $TitleSuffix
    $c = @{}
    foreach ($name in 'VersionText', 'BtnRescan', 'DiskList', 'DiskHint', 'RbUpdate', 'RbWipe', 'VendorPanel', 'CbApps', 'CbWiFi',
                      'CbEject', 'CbRebuild', 'CbCleanup', 'Summary', 'StyleCombo', 'BtnBuild', 'BtnExit') { $c[$name] = $main.FindName($name) }
    $c.VersionText.Text = "Version $Version   |   Makes a bootable USB that installs Windows 11 and stops at the Administrator desktop."

    # Everything the handlers below need to remember lives in this one table.
    $ui = @{ Disks = @(); VendorBoxes = @{}; Loading = $false }

    # One checkbox per vendor module found in the package (Dell today; a new Lenovo.ps1 appears here by itself).
    foreach ($v in $Vendors) {
        $cb = New-Object System.Windows.Controls.CheckBox
        $cb.Content = "$($v.Name) update tool"
        $cb.IsChecked = $true
        $cb.ToolTip = $(if ($v.Description) { $v.Description } else { "Runs $($v.Name)'s own update tool during deployment." }) +
                      " Unticked, $($v.Name) computers still deploy, with drivers from Windows Update only."
        [void]$c.VendorPanel.Children.Add($cb)
        $ui.VendorBoxes[$v.Name] = $cb
    }


    # Status colours, from the active style.
    $red = New-Brush $T.Danger; $plain = New-Brush $T.Text; $green = New-Brush $T.Good; $amber = New-Brush $T.Amber; $muted = New-Brush $T.Muted

    $selectedDisk = {
        $i = $c.DiskList.SelectedIndex
        if ($i -lt 0 -or $i -ge $ui.Disks.Count) { return $null }
        return $ui.Disks[$i]
    }

    # Re-reads everything on screen that depends on the current choices.
    $refresh = {
        if ($ui.Loading) { return }
        $disk = & $selectedDisk
        $isDeploy = [bool]($disk -and $disk.IsDeployUsb)
        $c.RbUpdate.IsEnabled = $isDeploy
        if (-not $isDeploy -and $c.RbUpdate.IsChecked) { $c.RbWipe.IsChecked = $true }
        $c.RbWipe.IsEnabled = [bool]$disk

        # Boot environment: will the saved one be reused?
        $pe = Get-WinPEInfo
        $rebuild = $true
        if (-not $pe) { $c.CbRebuild.ToolTip = 'This PC has no saved boot environment yet, so one is built either way: 20-40 minutes the first time, a few minutes per USB after that.' }
        else {
            $c.CbRebuild.ToolTip = "Picks up a newer OSDCloud and newer boot drivers; adds about 10 minutes. The saved one was built $($pe.Built) with OSDCloud $($pe.OSDModule), $(if ($pe.WiFi) { 'with' } else { 'without' }) Wi-Fi."
            $rebuild = [bool]$c.CbRebuild.IsChecked -or ([bool]$pe.WiFi -ne [bool]$c.CbWiFi.IsChecked)
        }

        # Bottom line
        if (-not $disk) {
            $c.Summary.Foreground = $plain
            $c.Summary.Text = 'Select a USB drive to begin.'
            $c.BtnBuild.IsEnabled = $false
            return
        }
        $c.BtnBuild.IsEnabled = $true
        $label = "Disk $($disk.Number) ($($disk.Name), $($disk.SizeGB) GB)"
        $time = $(if ($rebuild) { $(if ($pe) { ' The boot environment will be rebuilt (10-20 minutes).' } else { ' First build on this PC: 20-40 minutes.' }) } else { ' About 5 minutes.' })
        if ($c.RbWipe.IsChecked) { $c.Summary.Foreground = $red; $c.Summary.Text = "$label will be ERASED and built from scratch.$time"; $c.BtnBuild.Content = 'Erase and build' }
        else { $c.Summary.Foreground = $plain; $c.Summary.Text = "$label will be updated. Cached Windows images stay.$time"; $c.BtnBuild.Content = 'Update USB' }
    }

    # Fills the drive list. Drives that cannot be used are shown greyed out with the reason.
    $scan = {
        $ui.Loading = $true
        $c.DiskList.Items.Clear()
        $ui.Disks = @(Get-UsbDisks)
        $usable = @()
        for ($i = 0; $i -lt $ui.Disks.Count; $i++) {
            $d = $ui.Disks[$i]
            $why = Test-UsbDisk $d
            # Three short lines per drive: what it is, what is on it, and what the builder makes of it.
            $line1 = New-Object System.Windows.Controls.TextBlock
            $line1.FontSize = 13; $line1.FontWeight = 'SemiBold'
            $letters = @($d.Details | ForEach-Object { ($_ -split ' ')[0] } | Where-Object { $_ -match '^[A-Z]:$' }) -join ' '
            $line1.Text = "Disk $($d.Number)   $(if ($letters) { "$letters   " })$($d.Name)   $($d.SizeGB) GB"

            $line2 = New-Object System.Windows.Controls.TextBlock
            $line2.FontSize = 11.5; $line2.Foreground = $muted; $line2.TextWrapping = 'Wrap'
            $line2.Text = $(if ($d.Details) { $d.Details -join '    |    ' } else { 'No partitions (blank or unreadable drive)' })

            $line3 = New-Object System.Windows.Controls.TextBlock
            $line3.FontSize = 11.5; $line3.TextWrapping = 'Wrap'
            if ($why) { $line3.Text = "Cannot be used: $why."; $line3.Foreground = $red }
            elseif ($d.IsDeployUsb) {
                $line3.Foreground = $green
                $facts = @($(if ($d.Stamp) { "v$($d.Stamp.Version) by $($d.Stamp.BuiltBy)" } else { 'built by hand (no build record)' }))
                if ($d.Stamp -and $d.Stamp.AutomateAgent) { $facts += 'still carries the Automate agent - update to remove it' }
                if ($d.Stamp -and $d.Stamp.AppsDeploy) { $facts += 'Apps Deploy menu' }
                if ($d.Stamp -and $d.Stamp.WiFi) { $facts += 'Wi-Fi boot' }
                $facts += $(if ($d.Cached -and $d.Cached.Count) { "$($d.Cached.Count) cached Windows image(s), $($d.Cached.GB) GB" } else { 'no cached Windows images' })
                $line3.Text = 'RANDYS deployment USB - ' + ($facts -join '  |  ')
            }
            else { $line3.Text = 'Not a deployment USB yet'; $line3.Foreground = $plain }
            # Fourth line, deployment USBs only: how old it is. Amber once it is past the update interval.
            $line4 = New-Object System.Windows.Controls.TextBlock
            $line4.FontSize = 12; $line4.FontWeight = 'SemiBold'; $line4.TextWrapping = 'Wrap'
            if ($d.IsDeployUsb -and -not $why) {
                if ($null -eq $d.AgeDays) { $line4.Text = 'Last updated: unknown - update recommended'; $line4.Foreground = $amber }
                else {
                    $ago = $(if ($d.AgeDays -le 0) { 'today' } elseif ($d.AgeDays -eq 1) { 'yesterday' } else { "$($d.AgeDays) days ago" })
                    $stale = $d.AgeDays -gt $Settings.UpdateAfterDays
                    $line4.Text = "Last updated: $($d.Stamp.Built) ($ago)" + $(if ($stale) { " - update recommended (older than $($Settings.UpdateAfterDays) days)" } else { '' })
                    $line4.Foreground = $(if ($stale) { $amber } else { $green })
                }
            }
            else { $line4.Visibility = 'Collapsed' }
            $panel = New-Object System.Windows.Controls.StackPanel
            $panel.Margin = '4,3,4,4'
            [void]$panel.Children.Add($line1); [void]$panel.Children.Add($line2); [void]$panel.Children.Add($line3); [void]$panel.Children.Add($line4)
            $panel.ToolTip = $(if ($d.Serial) { "Serial number: $($d.Serial)" } else { 'This drive reports no serial number' })
            $item = New-Object System.Windows.Controls.ListBoxItem
            $item.Content = $panel
            $item.IsEnabled = -not $why
            [void]$c.DiskList.Items.Add($item)
            if (-not $why) { $usable += $i }
        }
        # The hint line only appears when there is nothing to pick.
        $c.DiskHint.Text = $(if (-not $ui.Disks) { 'No USB drive found. Plug one in (16 GB or larger) and click Rescan.' } elseif ($usable.Count -eq 0) { 'None of these drives can be used.' } else { '' })
        $c.DiskHint.Visibility = $(if ($c.DiskHint.Text) { 'Visible' } else { 'Collapsed' })
        # Pre-select only when there is no doubt: exactly one usable drive.
        if ($usable.Count -eq 1) {
            $c.DiskList.SelectedIndex = $usable[0]
            if ($ui.Disks[$usable[0]].IsDeployUsb) { $c.RbUpdate.IsChecked = $true } else { $c.RbWipe.IsChecked = $true }
        }
        $ui.Loading = $false
        & $refresh
    }

    # Turns the ticked boxes into the worker's parameters (see the worker's param() block).
    $getChoices = {
        $disk = & $selectedDisk
        $mode = $(if ($c.RbWipe.IsChecked) { 'Wipe' } else { 'Update' })
        $skip = @($ui.VendorBoxes.Keys | Where-Object { -not $ui.VendorBoxes[$_].IsChecked } | Sort-Object)
        $a = "-DiskNumber $($disk.Number) -Mode $mode -ExpectDisk `"$($disk.Fingerprint)`""
        if (-not $c.CbApps.IsChecked)  { $a += ' -NoAppsDeploy' }
        if ($skip)                     { $a += " -SkipVendor $($skip -join ',')" }
        if ($c.CbWiFi.IsChecked)       { $a += ' -WiFi' }
        if ($c.CbEject.IsChecked)      { $a += ' -Eject' }
        if ($c.CbRebuild.IsChecked)    { $a += ' -RebuildWinPE' }
        if ($c.CbCleanup.IsChecked)    { $a += ' -Cleanup' }
        return @{ Disk = $disk; Mode = $mode; Args = $a }
    }


    $c.BtnRescan.Add_Click({ & $scan })
    $c.DiskList.Add_SelectionChanged({
        if ($ui.Loading) { return }
        $d = & $selectedDisk
        if ($d) { if ($d.IsDeployUsb) { $c.RbUpdate.IsChecked = $true } else { $c.RbWipe.IsChecked = $true } }
        & $refresh
    })
    foreach ($box in @($c.RbUpdate, $c.RbWipe, $c.CbApps, $c.CbWiFi, $c.CbRebuild, $c.CbCleanup) + @($ui.VendorBoxes.Values)) {
        $box.Add_Checked({ & $refresh })
        $box.Add_Unchecked({ & $refresh })
    }
    $c.BtnExit.Add_Click({ $main.Close() })

    $c.BtnBuild.Add_Click({
        $choice = & $getChoices
        $disk = $choice.Disk
        if (-not $disk) { return }
        if ($choice.Mode -eq 'Wipe') {
            $text = "Disk $($disk.Number):  $($disk.Name),  $($disk.SizeGB) GB`n`n$(if ($disk.Details) { $disk.Details -join "`n" } else { 'No partitions' })`n`n" +
                    'EVERYTHING on this drive will be deleted. This cannot be undone.'
            if (-not (Show-Message -Owner $main -YesNo -YesText 'Erase this drive' -NoText 'Cancel' -Title 'Erase this USB drive?' -Text $text)) { return }
        }
        $what = "Disk $($disk.Number) ($($disk.Name), $($disk.SizeGB) GB) - $(if ($choice.Mode -eq 'Wipe') { 'erase and build' } else { 'update' })"
        $outcome = Show-Progress -WorkerArgs $choice.Args -What $what -Owner $main
        if ($outcome -eq 'again') {
            $c.CbRebuild.IsChecked = $false                 # it has just been rebuilt; do not do it again for the next USB
            & $scan
        }
        else { $main.Close() }
    })


    & $scan

    # Redrawn in another style: put back what the previous window had chosen, in the same place.
    if ($Carry) {
        $main.WindowStartupLocation = 'Manual'; $main.Left = $Carry.Left; $main.Top = $Carry.Top
        for ($i = 0; $i -lt $ui.Disks.Count; $i++) {
            if ($Carry.Disk -and $ui.Disks[$i].Fingerprint -eq $Carry.Disk -and -not (Test-UsbDisk $ui.Disks[$i])) { $c.DiskList.SelectedIndex = $i }
        }
        if ($Carry.Mode -eq 'Wipe') { $c.RbWipe.IsChecked = $true } elseif ($c.RbUpdate.IsEnabled) { $c.RbUpdate.IsChecked = $true }
        foreach ($name in $Carry.Boxes.Keys) { $c[$name].IsChecked = $Carry.Boxes[$name] }
        foreach ($name in $Carry.Vendors.Keys) { if ($ui.VendorBoxes[$name]) { $ui.VendorBoxes[$name].IsChecked = $Carry.Vendors[$name] } }
        # The window this one replaces stays on screen until this one has drawn itself on top.
        $main.Add_ContentRendered({ try { $Carry.Old.Hide() } catch { } })
    }

    # Style dropdown (filled and set before its handler is attached, so setting it does not fire).
    foreach ($name in $ThemeOrder) { [void]$c.StyleCombo.Items.Add($name) }
    $c.StyleCombo.SelectedItem = $ThemeName
    $c.StyleCombo.Add_SelectionChanged({
        $pick = [string]$c.StyleCombo.SelectedItem
        if (-not $pick -or $pick -eq $ThemeName) { return }
        $disk = & $selectedDisk
        $state = @{
            Old = $main; Left = $main.Left; Top = $main.Top
            Disk = $(if ($disk) { $disk.Fingerprint }); Mode = $(if ($c.RbWipe.IsChecked) { 'Wipe' } else { 'Update' })
            Boxes = @{}; Vendors = @{}
        }
        foreach ($name in 'CbApps', 'CbWiFi', 'CbEject', 'CbRebuild', 'CbCleanup') { $state.Boxes[$name] = [bool]$c[$name].IsChecked }
        foreach ($name in $ui.VendorBoxes.Keys) { $state.Vendors[$name] = [bool]$ui.VendorBoxes[$name].IsChecked }
        Set-UiTheme -Name $pick -Save
        $main.IsEnabled = $false
        Show-Main -Carry $state                         # the new window; returns when IT is closed
        try { $main.Close() } catch { }                 # this (old, already hidden) window is done too
    })

    [void]$main.ShowDialog()
}

$identity = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    [void](Show-Message -Title 'Administrator rights needed' -Text 'Start the builder with Build-OSDCloudUSB.bat: it asks for administrator rights by itself.')
    exit 1
}
try { $Vendors = @(Get-VendorModules $PSScriptRoot) }
catch { [void](Show-Message -Title 'The package is incomplete' -Text "$_`n`nFolder: $PSScriptRoot"); exit 1 }

Show-Main
