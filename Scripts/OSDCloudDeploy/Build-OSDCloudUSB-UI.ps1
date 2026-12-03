#Requires -Version 5.1
<#
Build-OSDCloudUSB-UI.ps1 - the window of the RANDYS OSDCloud USB builder.

Started by Build-OSDCloudUSB.bat (or -Test.bat). It only collects choices and shows progress;
all the real work is in Build-OSDCloudUSB.ps1 (the worker), which this window starts as a
separate, hidden process. The two are connected by nothing but the worker's output file, so a
busy worker can never freeze the window (same design as AppsDeploy).

Layout of this file:
  1. Look            - shared colours and button styles (the AppsDeploy look)
  2. Small dialogs   - Show-Message (OK or Yes/No)
  3. Progress window - Show-Progress: starts the worker, shows its output, offers "another USB"
  4. Main window     - the choices, and the Build button that ties it together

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
$Look = @'
    <Window.Resources>
        <LinearGradientBrush x:Key="Sky" StartPoint="0,0" EndPoint="0,1">
            <GradientStop Color="#FFEAF6FF" Offset="0"/>
            <GradientStop Color="#FFCFE9FB" Offset="0.45"/>
            <GradientStop Color="#FFB7DDF6" Offset="1"/>
        </LinearGradientBrush>
        <LinearGradientBrush x:Key="Banner" StartPoint="0,0" EndPoint="0,1">
            <GradientStop Color="#FF6FBDEB" Offset="0"/>
            <GradientStop Color="#FF2E8BCB" Offset="0.5"/>
            <GradientStop Color="#FF1C6FAE" Offset="1"/>
        </LinearGradientBrush>
        <Style x:Key="Btn" TargetType="Button">
            <Setter Property="Foreground" Value="#FF0B3B5E"/>
            <Setter Property="FontFamily" Value="Segoe UI"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="Padding" Value="18,6"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Grid>
                            <Border x:Name="bg" CornerRadius="6" BorderThickness="1" BorderBrush="#FF5A9FD0">
                                <Border.Background>
                                    <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
                                        <GradientStop Color="#FFF4FBFF" Offset="0"/>
                                        <GradientStop Color="#FFD3ECFB" Offset="0.5"/>
                                        <GradientStop Color="#FFA9D8F3" Offset="1"/>
                                    </LinearGradientBrush>
                                </Border.Background>
                            </Border>
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" Margin="{TemplateBinding Padding}"/>
                        </Grid>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="bg" Property="BorderBrush" Value="#FF1C6FAE"/>
                                <Setter TargetName="bg" Property="BorderThickness" Value="2"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter Property="Opacity" Value="0.45"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="BtnMain" TargetType="Button" BasedOn="{StaticResource Btn}">
            <Setter Property="FontWeight" Value="SemiBold"/>
        </Style>
        <Style x:Key="Card" TargetType="Border">
            <Setter Property="Background" Value="#D8FFFFFF"/>
            <Setter Property="BorderBrush" Value="#FF9CCBEA"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="CornerRadius" Value="8"/>
            <Setter Property="Padding" Value="14,10,14,12"/>
            <Setter Property="Margin" Value="0,0,0,10"/>
        </Style>
        <Style x:Key="CardTitle" TargetType="TextBlock">
            <Setter Property="FontSize" Value="14"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Foreground" Value="#FF0B3B5E"/>
            <Setter Property="Margin" Value="0,0,0,6"/>
        </Style>
        <Style x:Key="Note" TargetType="TextBlock">
            <Setter Property="FontSize" Value="11.5"/>
            <Setter Property="Foreground" Value="#FF3F6680"/>
            <Setter Property="TextWrapping" Value="Wrap"/>
            <Setter Property="Margin" Value="20,1,0,7"/>
        </Style>
        <!-- Options explain themselves in a tooltip (hover), like the Apps Deploy menu. -->
        <Style TargetType="ToolTip">
            <Setter Property="MaxWidth" Value="380"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="ContentTemplate">
                <Setter.Value>
                    <DataTemplate><TextBlock Text="{Binding}" TextWrapping="Wrap"/></DataTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="CheckBox">
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="Foreground" Value="#FF10324C"/>
            <Setter Property="Margin" Value="0,5,0,0"/>
            <Setter Property="ToolTipService.ShowDuration" Value="30000"/>
            <Setter Property="ToolTipService.ShowOnDisabled" Value="True"/>
        </Style>
        <Style TargetType="RadioButton">
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="Foreground" Value="#FF10324C"/>
            <Setter Property="Margin" Value="0,5,0,0"/>
            <Setter Property="ToolTipService.ShowDuration" Value="30000"/>
            <Setter Property="ToolTipService.ShowOnDisabled" Value="True"/>
        </Style>
    </Window.Resources>
'@
$XmlNs = 'xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"'

function New-Brush { param([string]$Hex) New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString($Hex)) }

# ============================== 2. SMALL DIALOGS ==============================
# Returns $true for OK / Yes. With -YesNo the safe answer (No) is the default button.
function Show-Message {
    param([string]$Title, [string]$Text, [switch]$YesNo, [string]$YesText = 'Yes', [string]$NoText = 'No', $Owner)
    $xaml = @"
<Window $XmlNs Title="RANDYS OSDCloud USB" SizeToContent="Height" Width="500" ResizeMode="NoResize"
        WindowStartupLocation="CenterOwner" FontFamily="Segoe UI" ShowInTaskbar="False">
$Look
    <Border Background="{StaticResource Sky}">
        <StackPanel>
            <Border Background="{StaticResource Banner}" Padding="18,10">
                <TextBlock x:Name="TitleText" Foreground="White" FontSize="15" FontWeight="SemiBold" TextWrapping="Wrap"/>
            </Border>
            <TextBlock x:Name="BodyText" Margin="18,14,18,6" TextWrapping="Wrap" FontSize="13" Foreground="#FF10324C"/>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="18,10,18,14">
                <Button x:Name="BtnYes" Style="{StaticResource BtnMain}" MinWidth="90" Margin="0,0,10,0"/>
                <Button x:Name="BtnNo" Style="{StaticResource Btn}" MinWidth="90" IsCancel="True"/>
            </StackPanel>
        </StackPanel>
    </Border>
</Window>
"@
    $dlg = [Windows.Markup.XamlReader]::Parse($xaml)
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
        WindowStartupLocation="CenterOwner" FontFamily="Segoe UI">
$Look
    <Border Background="{StaticResource Sky}">
        <Grid>
            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>
            <Border Grid.Row="0" Background="{StaticResource Banner}" Padding="20,12">
                <StackPanel>
                    <TextBlock x:Name="HeaderText" Text="Starting..." Foreground="White" FontSize="17" FontWeight="SemiBold"/>
                    <TextBlock x:Name="SubText" Foreground="#E6F4FF" FontSize="12" Margin="0,2,0,0" TextWrapping="Wrap"/>
                </StackPanel>
            </Border>
            <Border Grid.Row="1" Margin="12,10,12,4" CornerRadius="8" Background="#FF0C1B26" BorderBrush="#FF2E4A5E" BorderThickness="1" Padding="6">
                <RichTextBox x:Name="LogBox" IsReadOnly="True" Background="Transparent" BorderThickness="0"
                             VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled"
                             FontFamily="Consolas" FontSize="12.5" Foreground="#FFE8EEF2" IsUndoEnabled="False"/>
            </Border>
            <Grid Grid.Row="2" Margin="14,8">
                <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                <StackPanel Grid.Column="0" VerticalAlignment="Center">
                    <ProgressBar x:Name="Busy" IsIndeterminate="True" Height="6" Width="220" HorizontalAlignment="Left" Margin="0,0,0,4"/>
                    <TextBlock x:Name="StatusText" FontSize="12" Foreground="#FF1C6FAE" TextWrapping="Wrap"/>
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
    $win = [Windows.Markup.XamlReader]::Parse($xaml)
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
        Plain = New-Brush '#FFE8EEF2'; Step = New-Brush '#FF7FC8F8'; Warn = New-Brush '#FFFFD166'
        Bad = New-Brush '#FFFF7B72';   Good = New-Brush '#FF7EE787'; Dim = New-Brush '#FF8A9BA8'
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
$identity = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    [void](Show-Message -Title 'Administrator rights needed' -Text 'Start the builder with Build-OSDCloudUSB.bat: it asks for administrator rights by itself.')
    exit 1
}
try { $Vendors = @(Get-VendorModules $PSScriptRoot) }
catch { [void](Show-Message -Title 'The package is incomplete' -Text "$_`n`nFolder: $PSScriptRoot"); exit 1 }

$mainXaml = @"
<Window $XmlNs Title="RANDYS OSDCloud USB Builder" Width="720" SizeToContent="Height" MinWidth="620" MaxHeight="900"
        WindowStartupLocation="CenterScreen" FontFamily="Segoe UI">
$Look
    <Border Background="{StaticResource Sky}">
        <Grid>
            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>

            <Border Grid.Row="0" Background="{StaticResource Banner}" Padding="22,14">
                <StackPanel>
                    <TextBlock Text="RANDYS OSDCloud USB Builder" Foreground="White" FontSize="21" FontWeight="SemiBold"/>
                    <TextBlock x:Name="VersionText" Foreground="#E6F4FF" FontSize="12.5" Margin="0,3,0,0" TextWrapping="Wrap"/>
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
                            <ListBox x:Name="DiskList" MinHeight="70" MaxHeight="270" ScrollViewer.HorizontalScrollBarVisibility="Disabled" BorderBrush="#FF9CCBEA" Background="#F4FFFFFF"/>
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

            <Border Grid.Row="2" Padding="16,8,16,12">
                <Grid>
                    <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                    <TextBlock x:Name="Summary" Grid.Column="0" FontSize="12.5" TextWrapping="Wrap" VerticalAlignment="Center" Margin="0,0,14,0"/>
                    <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                        <Button x:Name="BtnBuild" Style="{StaticResource BtnMain}" Content="Build USB" MinWidth="120" Margin="0,0,10,0"/>
                        <Button x:Name="BtnExit" Style="{StaticResource Btn}" Content="Close" MinWidth="80"/>
                    </StackPanel>
                </Grid>
            </Border>
        </Grid>
    </Border>
</Window>
"@
$main = [Windows.Markup.XamlReader]::Parse($mainXaml)
$main.Title += $TitleSuffix
$c = @{}
foreach ($name in 'VersionText', 'BtnRescan', 'DiskList', 'DiskHint', 'RbUpdate', 'RbWipe', 'VendorPanel',
                  'CbApps', 'CbWiFi', 'CbEject', 'CbRebuild', 'CbCleanup', 'Summary', 'BtnBuild', 'BtnExit') { $c[$name] = $main.FindName($name) }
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

$red = New-Brush '#FFB3261E'; $blue = New-Brush '#FF10324C'; $green = New-Brush '#FF1E6B2E'; $amber = New-Brush '#FF8A5A00'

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
        $c.Summary.Foreground = $blue
        $c.Summary.Text = 'Select a USB drive to begin.'
        $c.BtnBuild.IsEnabled = $false
        return
    }
    $c.BtnBuild.IsEnabled = $true
    $label = "Disk $($disk.Number) ($($disk.Name), $($disk.SizeGB) GB)"
    $time = $(if ($rebuild) { $(if ($pe) { ' The boot environment will be rebuilt (10-20 minutes).' } else { ' First build on this PC: 20-40 minutes.' }) } else { ' About 5 minutes.' })
    if ($c.RbWipe.IsChecked) { $c.Summary.Foreground = $red; $c.Summary.Text = "$label will be ERASED and built from scratch.$time"; $c.BtnBuild.Content = 'Erase and build' }
    else { $c.Summary.Foreground = $blue; $c.Summary.Text = "$label will be updated. Cached Windows images stay.$time"; $c.BtnBuild.Content = 'Update USB' }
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
        $line2.FontSize = 11.5; $line2.Foreground = New-Brush '#FF3F6680'; $line2.TextWrapping = 'Wrap'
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
        else { $line3.Text = 'Not a deployment USB yet'; $line3.Foreground = $blue }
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
[void]$main.ShowDialog()
