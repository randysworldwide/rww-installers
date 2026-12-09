#Requires -Version 5.1
<#
.SYNOPSIS
    AppsDeploy v2 -- UI process (WPF). Selection window + Progress
    window. Does NO install work itself: it builds a job plan, launches
    AppsDeploy-Worker.ps1 as a SEPARATE process, and tails the run log.

.DESCRIPTION
    Repo: randysworldwide/rww-installers
    Path: Scripts/AppsDeploy2/AppsDeploy-UI.ps1

    ARCHITECTURE (the point of the redesign): the v1 progress window
    froze under install load and four separate fixes never fully cured
    it. Here the UI and the work live in different PROCESSES, connected
    only by a log file -- no shared thread, message pump, apartment, or
    priority class, so that whole failure class is impossible by
    construction.

    WINDOW MODEL (requirement: both windows stay up together): the
    Selection window stays OPEN the whole session. When a run starts,
    the Progress window opens MODELESS with the Selection window as its
    owner (so it always sits above it), and the Selection window dims
    (opacity drop) with its CONTENT disabled -- its title bar stays
    live, so it can still be moved and resized, just not clicked. A
    dispatcher frame pumps messages until the Progress window closes;
    then the Selection window re-enables and RE-SCANS, so its
    checkboxes always reflect what is actually installed now. This is
    deliberately modeless: a modal child would disable the owner's
    chrome and make it immovable.

    DESIRED-STATE SELECTION: installed apps start CHECKED, so the
    opening state means "no changes". Proceed shows a diff (install X,
    uninstall Y, N unchanged) before anything runs -- without that, a
    tech adding one app would silently uninstall everything unchecked.

    CANCEL: closing the Progress window (X / Alt+F4) mid-run asks "Are
    you sure you want to cancel the install?". On Yes it kills the
    worker's whole process tree (taskkill /T /F -- which also takes
    down a wedged msiexec/vendor child, something v1 never could), lets
    MSI's transactional rollback clean the in-flight MSI, then runs a
    best-effort cleanup sweep of that ONE app in the background while
    the window keeps streaming the sweep's log. Completed steps are
    final by design. When the sweep finishes, you land back on the
    (re-scanned) Selection window.

    SYSTEM / BACKSTAGE: when running as SYSTEM with other users
    actively logged on, a plan that includes uninstalls gets an extra
    confirmation naming those users first.
#>

[CmdletBinding()]
param(
    # Default resolved in the body, NOT here: $PSScriptRoot is not
    # reliably populated while param() default expressions are being
    # evaluated (confirmed on a real machine -- powershell -File launch
    # hit 'Cannot bind argument... empty string'). In the script body it
    # is always valid.
    [string]$ManifestPath,
    # LOCAL TEST MODE is purely a LABEL: v2 always runs whatever files sit
    # next to this script -- there is no runtime GitHub fetching to bypass
    # (unlike v1). The switch just stamps the windows, dialogs and log so
    # a test run can never be mistaken for a production one in logs or
    # screenshots. AppsDeploy-Test.bat passes it; the production
    # AppsDeploy.bat (which downloads the latest files from the repo
    # first) does not.
    [switch]$LocalTest,
    # Force the text-menu front-end (it also engages automatically on
    # desktops that cannot display WPF windows, such as Backstage).
    [switch]$ConsoleMode
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework

# Software rendering, unconditionally: WPF's default hardware pipeline
# paints NOTHING on desktops without real DWM composition -- the whole
# window renders black in ConnectWise Backstage (CONFIRMED on a real
# Backstage session). Software mode costs nothing perceptible for a
# form like this and also survives flaky RDP/virtual-desktop rendering.
[System.Windows.Media.RenderOptions]::ProcessRenderMode = [System.Windows.Interop.RenderMode]::SoftwareOnly
# And keep WPF's render loop ALIVE on desktops that report no display
# device (hidden/headless sessions): without this switch WPF silently
# stops rendering there even in software mode.
try {
    [System.AppContext]::SetSwitch('Switch.System.Windows.Media.ShouldRenderEvenWhenNoDisplayDevicesAreAvailable', $true)
} catch {}

Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase

# Resolve our own folder here, where automatic variables are dependable.
$script:AppRoot = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
if ([string]::IsNullOrWhiteSpace($ManifestPath)) { $ManifestPath = Join-Path $script:AppRoot 'AppsDeploy-Manifest.ps1' }

. $ManifestPath

$script:TitleSuffix = if ($LocalTest) { ' (LOCAL TEST MODE)' } else { '' }
$script:LogDir     = if ($LocalTest) { "$env:ProgramData\RWW\AppsDeployTest\Logs" } else { "$env:ProgramData\RWW\AppsDeploy\Logs" }
$script:WorkerPath = Join-Path $script:AppRoot 'AppsDeploy-Worker.ps1'
$script:PsExe      = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path $script:LogDir)) { New-Item -Path $script:LogDir -ItemType Directory -Force | Out-Null }

function Test-IsElevated {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) -or $id.IsSystem
}
function Test-IsSystem { [Security.Principal.WindowsIdentity]::GetCurrent().IsSystem }

function Get-ActiveUserSessions {
    # Other humans logged on (matters for SYSTEM/Backstage uninstalls).
    $users = @()
    try {
        $raw = (& quser.exe 2>$null)
        if ($raw) {
            $users = @($raw | Select-Object -Skip 1 | ForEach-Object {
                ($_ -replace '^[>\s]+', '') -split '\s+' | Select-Object -First 1
            } | Where-Object { $_ })
        }
    } catch {}
    return $users
}

function Wait-WindowClosed {
    # Shows a window MODELESS and pumps a dispatcher frame until it
    # closes. DispatcherTimers keep ticking inside the frame, and the
    # owner window's chrome stays alive (unlike ShowDialog).
    # -Hold: a hashtable that receives the frame (as .Frame), so a
    # handler can end the wait WITHOUT closing the window -- the Style
    # dropdown does this to keep the old window on screen until its
    # replacement has been drawn.
    param([System.Windows.Window]$Window, [hashtable]$Hold)
    $frame = New-Object System.Windows.Threading.DispatcherFrame
    if ($Hold) { $Hold.Frame = $frame }
    $Window.Add_Closed({ $frame.Continue = $false }.GetNewClosure())
    $Window.Show()
    [System.Windows.Threading.Dispatcher]::PushFrame($frame)
}

# ------------------------------ Styles ------------------------------
# Three looks, chosen with the Style dropdown at the bottom-left of the
# menu and remembered per machine:
#   RANDYS         (default) the RANDYS internal-tool styleguide: white
#                  cards on light gray, brand-black text, copper primary
#                  button, brand-orange accent and focus ring.
#   RANDYS Dark    the styleguide's dark mode (dark brown).
#   Frutiger Aero  the original sky-blue glossy look.
# Every color and font the windows use comes from the active style's
# table below ($script:Th) -- no color is written anywhere else in this
# file. The XAML resource keys keep their historical 'Aero...' names in
# both styles so the window markup does not care which one is active.
$script:Themes = @{
    'RANDYS' = @{
        Font = 'Mona Sans, Segoe UI'; MonoFont = 'Monaspace Neon, Cascadia Mono, Consolas'
        SkyStops    = @(@('#FFF3F4F6', 0), @('#FFF3F4F6', 1))
        # Brand-orange bar across the top of a white header.
        BannerStops = @(@('#FFF26122', 0), @('#FFF26122', 0.07), @('#FFFFFFFF', 0.07), @('#FFFFFFFF', 1))
        GlossStops  = @(@('#00FFFFFF', 0), @('#00FFFFFF', 1))
        BtnFg = '#FF231F20'; BtnBorder = '#FFD1D5DB'; BtnStops = @('#FFFFFFFF', '#FFFFFFFF', '#FFFFFFFF'); BtnGloss = '#00FFFFFF'
        BtnHoverBorder = '#FFD1D5DB'; BtnHoverTint = '#14231F20'; BtnWeight = 'Medium'
        PrimFg = '#FFFFFFFF'; PrimBorder = '#FF8D5835'; PrimStops = @('#FF8D5835', '#FF8D5835', '#FF8D5835'); PrimWeight = 'Medium'
        TogFg = '#FF231F20'; TogBorder = '#FFD1D5DB'; TogBg = '#FFFFFFFF'; TogOnBg = '#FFF26122'; TogOnBorder = '#FFF26122'; TogOnFg = '#FF231F20'
        Focus = '#FFF26122'; Radius = '6'
        HeaderText = '#FF231F20'; HeaderSub = '#FF374151'
        Base = '#FF231F20'; Text = '#FF231F20'; TextStrong = '#FF231F20'; Muted = '#FF4B5563'; Faint = '#FF6B7280'; CategoryHeader = '#FF231F20'
        CardBg = '#FFFFFFFF'; CardBorder = '#FFE5E7EB'; CardRadius = '6'; FooterBg = '#FFFFFFFF'
        LogBg = '#FF231F20'; LogBorder = '#FF423D3C'
        LogInfo = '#FFF1EEEC'; LogWarn = '#FFFCD34D'; LogError = '#FFF87171'; LogSuccess = '#FF4ADE80'; LogCmd = '#FF93C5FD'
        PendInstall = '#FF1D4ED8'; PendUninstall = '#FFB91C1C'; PendUpdate = '#FF15803D'; Amber = '#FFB45309'
        Installed = '#FF15803D'; NotInstalled = '#FF6B7280'
        PulseRun = '#FF3B82F6'; PulseIdle = '#FF9CA3AF'; PulseGood = '#FF4ADE80'; DoneOk = '#FF16A34A'; DoneFail = '#FFDC2626'
    }
    # The styleguide's dark mode: dark brown, never gray or blue-black.
    # Page is brand black, each level up is a lighter brown, text is a
    # warm off-white. Status text uses the light end of each status
    # scale so it stays readable on brown.
    'RANDYS Dark' = @{
        Font = 'Mona Sans, Segoe UI'; MonoFont = 'Monaspace Neon, Cascadia Mono, Consolas'
        SkyStops    = @(@('#FF1B1919', 0), @('#FF1B1919', 1))
        BannerStops = @(@('#FFF26122', 0), @('#FFF26122', 0.07), @('#FF231F20', 0.07), @('#FF231F20', 1))
        GlossStops  = @(@('#00FFFFFF', 0), @('#00FFFFFF', 1))
        BtnFg = '#FFF1EEEC'; BtnBorder = '#FF57514F'; BtnStops = @('#FF2B2727', '#FF2B2727', '#FF2B2727'); BtnGloss = '#00FFFFFF'
        BtnHoverBorder = '#FF57514F'; BtnHoverTint = '#14FFFFFF'; BtnWeight = 'Medium'
        PrimFg = '#FFE8DDD4'; PrimBorder = '#FF795034'; PrimStops = @('#FF795034', '#FF795034', '#FF795034'); PrimWeight = 'Medium'
        TogFg = '#FFF1EEEC'; TogBorder = '#FF57514F'; TogBg = '#FF2B2727'; TogOnBg = '#FFF26122'; TogOnBorder = '#FFF26122'; TogOnFg = '#FF231F20'
        Focus = '#FFF26122'; Radius = '6'
        HeaderText = '#FFF1EEEC'; HeaderSub = '#FFD3CECB'
        Base = '#FFF1EEEC'; Text = '#FFF1EEEC'; TextStrong = '#FFF1EEEC'; Muted = '#FFBCB6B3'; Faint = '#FFA8A19E'; CategoryHeader = '#FFF1EEEC'
        CardBg = '#FF2B2727'; CardBorder = '#FF423D3C'; CardRadius = '6'; FooterBg = '#FF231F20'
        LogBg = '#FF1B1919'; LogBorder = '#FF423D3C'
        LogInfo = '#FFF1EEEC'; LogWarn = '#FFFCD34D'; LogError = '#FFF87171'; LogSuccess = '#FF4ADE80'; LogCmd = '#FF93C5FD'
        PendInstall = '#FF93C5FD'; PendUninstall = '#FFFCA5A5'; PendUpdate = '#FF86EFAC'; Amber = '#FFFCD34D'
        Installed = '#FF86EFAC'; NotInstalled = '#FFA8A19E'
        PulseRun = '#FF3B82F6'; PulseIdle = '#FF9CA3AF'; PulseGood = '#FF4ADE80'; DoneOk = '#FF16A34A'; DoneFail = '#FFDC2626'
    }
    'Frutiger Aero' = @{
        Font = 'Segoe UI'; MonoFont = 'Consolas'
        SkyStops    = @(@('#FFEAF6FF', 0), @('#FFCFE9FB', 0.45), @('#FFB7DDF6', 1))
        BannerStops = @(@('#FF6FBDEB', 0), @('#FF2E8BCB', 0.5), @('#FF1C6FAE', 1))
        GlossStops  = @(@('#A8FFFFFF', 0), @('#22FFFFFF', 0.5), @('#00FFFFFF', 0.52))
        BtnFg = '#FF0B3B5E'; BtnBorder = '#FF5A9FD0'; BtnStops = @('#FFF4FBFF', '#FFD3ECFB', '#FFA9D8F3'); BtnGloss = '#90FFFFFF'
        BtnHoverBorder = '#FF2E8BCB'; BtnHoverTint = '#00FFFFFF'; BtnWeight = 'Normal'
        PrimFg = '#FF0B3B5E'; PrimBorder = '#FF5A9FD0'; PrimStops = @('#FFF4FBFF', '#FFD3ECFB', '#FFA9D8F3'); PrimWeight = 'SemiBold'
        TogFg = '#FF0B3B5E'; TogBorder = '#FF5A9FD0'; TogBg = '#FFEAF6FF'; TogOnBg = '#FF8BD08B'; TogOnBorder = '#FF3E8E3E'; TogOnFg = '#FF0B3B5E'
        Focus = '#FF2E8BCB'; Radius = '6'
        HeaderText = '#FFFFFFFF'; HeaderSub = '#FFE6F4FF'
        Base = '#FF000000'; Text = '#FF10324C'; TextStrong = '#FF0B3B5E'; Muted = '#FF1C6FAE'; Faint = '#FF7A8FA3'; CategoryHeader = '#FF1C6FAE'
        CardBg = '#B0FFFFFF'; CardBorder = '#FF9CC9E8'; CardRadius = '8'; FooterBg = '#80FFFFFF'
        LogBg = '#FF0C1B26'; LogBorder = '#FF2E4A5E'
        LogInfo = '#FFE8EEF2'; LogWarn = '#FFFFB347'; LogError = '#FFFF6B6B'; LogSuccess = '#FF6FE89B'; LogCmd = '#FF7FC8F8'
        PendInstall = '#FF1565C0'; PendUninstall = '#FFC62828'; PendUpdate = '#FF00796B'; Amber = '#FFB26A00'
        Installed = '#FF2E7D32'; NotInstalled = '#FF8A8A8A'
        PulseRun = '#FF5FA8E8'; PulseIdle = '#FF9FB6C4'; PulseGood = '#FF6FE89B'; DoneOk = '#FF2FBE60'; DoneFail = '#FFE04848'
    }
}
$script:ThemeOrder = @('RANDYS', 'RANDYS Dark', 'Frutiger Aero')
$script:ThemeFile  = Join-Path $env:ProgramData 'RWW\AppsDeploy\style.txt'

function Set-UiTheme {
    # Makes one style active: its table becomes $script:Th, the shared
    # XAML resource block is rebuilt from it, and (with -Save) the choice
    # is remembered for the next run on this machine.
    param([string]$Name, [switch]$Save)
    if (-not $script:Themes.ContainsKey($Name)) { $Name = $script:ThemeOrder[0] }
    $script:ThemeName = $Name
    $script:Th = $script:Themes[$Name]
    $t = $script:Th
    $script:LevelBrushes = @{ 'INFO' = $t.LogInfo; 'WARN' = $t.LogWarn; 'ERROR' = $t.LogError; 'SUCCESS' = $t.LogSuccess; 'CMD' = $t.LogCmd }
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
                            <Border CornerRadius="6,6,3,3" Margin="1,1,1,0" VerticalAlignment="Top" Height="14" Background="$($t.BtnGloss)" IsHitTestVisible="False"/>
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
    $script:AeroResources = @"
    <Window.Resources>
        <LinearGradientBrush x:Key="AeroSky" StartPoint="0,0" EndPoint="0,1">$(& $stops $t.SkyStops)</LinearGradientBrush>
        <LinearGradientBrush x:Key="AeroBanner" StartPoint="0,0" EndPoint="0,1">$(& $stops $t.BannerStops)</LinearGradientBrush>
        <LinearGradientBrush x:Key="AeroGloss" StartPoint="0,0" EndPoint="0,1">$(& $stops $t.GlossStops)</LinearGradientBrush>
$(& $button 'AeroButton' $t.BtnFg $t.BtnBorder $t.BtnStops $t.BtnWeight)
$(& $button 'AeroPrimaryButton' $t.PrimFg $t.PrimBorder $t.PrimStops $t.PrimWeight)
        <Style x:Key="AeroToggle" TargetType="ToggleButton">
            <Setter Property="Foreground" Value="$($t.TogFg)"/>
            <Setter Property="FontFamily" Value="$($t.Font)"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="Padding" Value="12,5"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ToggleButton">
                        <Grid>
                            <Border x:Name="bg" CornerRadius="$($t.Radius)" BorderThickness="1" BorderBrush="$($t.TogBorder)" Background="$($t.TogBg)"/>
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" Margin="{TemplateBinding Padding}"/>
                        </Grid>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsKeyboardFocused" Value="True">
                                <Setter TargetName="bg" Property="BorderBrush" Value="$($t.Focus)"/>
                                <Setter TargetName="bg" Property="BorderThickness" Value="2"/>
                            </Trigger>
                            <Trigger Property="IsChecked" Value="True">
                                <Setter TargetName="bg" Property="Background" Value="$($t.TogOnBg)"/>
                                <Setter TargetName="bg" Property="BorderBrush" Value="$($t.TogOnBorder)"/>
                                <Setter Property="Foreground" Value="$($t.TogOnFg)"/>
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
            $dir = Split-Path -Parent $script:ThemeFile
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }
            Set-Content -LiteralPath $script:ThemeFile -Value $Name -Encoding ASCII
        } catch {}
    }
}

# Start on the style last chosen on this machine; RANDYS otherwise.
$savedTheme = ''
try { if (Test-Path -LiteralPath $script:ThemeFile) { $savedTheme = ([string](Get-Content -LiteralPath $script:ThemeFile -TotalCount 1)).Trim() } } catch {}
Set-UiTheme -Name $savedTheme

# The official RANDYS favicon (favicon-32x32.png from the styleguide,
# unchanged, base64) -- every window's title-bar and taskbar icon.
$script:RandysIconB64 = 'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAABC2lDQ1BpY2MAABiVY2BgXJGTnFvMJMDAkJtXUhTk7qQQERmlwH6HgZFBkoGZQZPBMjG5uMAxIMCHASf4do2BEURf1gWZxUAa4ExJLU5mYGD4wMDAEJ9cUFTCwMAIsounvKQAxI5gYGAQKYqIjGJgYMwBsdMh7AYQOwnCngJWExLkzMDAyMPAwOCQjsROQmJD7QIB1mSj5ExkhySXFpVBmVIMDAynGU8yJ7NO4sjm/iZgLxoobaL4UXOCkYT1JDfWwPLYt9kFVaydG2fVrMncX3v58EuD//9LUitKQJqdnQ0YQGGIHjYIsfxFDAwWXxkYmCcgxJJmMjBsb2VgkLiFEFNZwMDA38LAsO08APD9TdvF8UZ0AAAAtGVYSWZJSSoACAAAAAYAEgEDAAEAAAABAAAAGgEFAAEAAABWAAAAGwEFAAEAAABeAAAAKAEDAAEAAAACAAAAEwIDAAEAAAABAAAAaYcEAAEAAABmAAAAAAAAAPxJAgDoAwAA/EkCAOgDAAAGAACQBwAEAAAAMDIxMAGRBwAEAAAAAQIDAACgBwAEAAAAMDEwMAGgAwABAAAA//8AAAKgBAABAAAAIAAAAAOgBAABAAAAIAAAAAAAAAAZD0kBAAAACXBIWXMAABcSAAAXEgFnn9JSAAAKjUlEQVRYw4WXa4xd11WAv3Ue9z333vG87LFjT1x7nNaxcVzbSQmNSSiuQkpV1woVpRRIafsLCarKpISXKtTWUDdAENQFp6gVKk2aB2kBySJBTkiiJiae2LFTjzP2+DWe8czce2fu+56z1+LHXA/GtLCkrb10ztlrr7P23muvT7hJVBURwcwE8AAnIlintZIwsQdkt4hsM7MRESl0hy0Ak8Bx4EXgiJlNiwiADyhgZobnefxEUVXMDFX1zAyNO2iztkVVD5tZycxM49jUOVPVH9vMzFS11B2zxczoNu+6/mPlhg/9bp9UFx80s9jMTJt10yU9MjNnLlYzu7E5VY1UNb7BoVhVD5pZsvtj/s1OyPXJu73fDfmoqXtSPH+ru3yGxt//XizVkieprMjoLknd/xmzFStpNRoSeB5+GJongud5Alg33AoE3eU8ATwoIuNm5ouIAxAR5AZvfMCZ2Q7giIj0mnNR7Q/uD5LbPyBux4csmhgjcez7Ek2MIR/8NPV7H2Jm5hqd+iKITyKZYKC/3wb6+wiCQGzJeCwioZmVgT3AMRHxAbccelX1VBVV3aSqJXXOzKzTOf2KVb+4VyvNSGcX61aNzaZKi1Y5+pRVP7vZFv7ow1a6dN4W27FVFxZsdm7Oxk6ctLd/dMamZ65dXxpT1Y4tLUlJVUe7c3lmhmdmIiIqIkmwJ0SkFywCQqlXjN6VpEJPgrhN6dIkoWuRv+ejZL/6EhJ3CL+yl57yRSSbp1Grk0omUVXm5ubk7DsTxHFsIhIaRF3bT4pIUkTUzAR1zte4Q3fDmavMdsxF1jbT8rHntfnoQ7ZYq9vcfMmWxcXLavVPf9Wqn91s5Tdftnpn6Xm90bDZ2TlrtVp28eIl7XQiNXVLts1MXXxQow7qnC8aR9BpbZF07ng8ecqnuWjeu9/H1NUZBpNI57HPkP78t/CzBf7wkd/n5MmTpNNp1MVImMTiDnbqP8itXMPQnT/P6MaN7P3oXgrFIjPXZunJ5ZidnbVb1q1FT78C2YIE6zY7a9buIJE6ef3oPe6qJWs8cSAyU7tydVqr1aq11Wzx0d8099ZLtthR23rbu62/2GvDg0O2amDQVvUP2PDgkA2vXW8rV62x/kLR+vIFu/vOu+z4G29Yvd6weqNhExPn7PyFS2pm1vjugchVy2Zmj5sZns5PrQT2dv7t2yQ2bvdrKuabirqYlkFy893EJ17g7MQ52u0WxWKRbDZLLpcjm8uRSadJE9OTDOkfGGBgcJDxM2d45AtfIJNJ44lH7BzNelUaYImNd/id578NsFfnp1Z6Xt/wHq3MFuPzJ5y/9V4WZqZJpFLU6g3yHsiO+0mULnP+taNUm+3ljOmcWzrHnocfhHSiiGq1ShzHFHt7OXniJC+9+CKpVBLf94hi5er5SfxtP0d8bszpwlzR6xve4wG7ozefJ1x1q7U9XyyOpFark8/nAUN6h+C2nZz/zp/TlpDQ96jX6/z03Xfzg3/9F5569lme/qdn+d4zT/P+e+6h2WzieR6ddpsLk5NLDjvl1pG1zM7MiIonwdCIRWPPA+z2gG1u4k2Ckdu9VoS12m3UjFwuh6oSALr9w/zscIr+ICZG6HQ63LF9O6ObNrFl6xY23347O3bu5Nd+49dRt5Rf8DySmSytVpsgDOnp6SEIAuoOC27d4rlzYwDbPFM3orMX8deMSqteJYri5dTseT61xUVOltpMSC8fG1YqHSObTvGuDe8CIIoi4jgG4O3Tp4mdwxDSgce6YobpuXkG+vswM1KpFM1ajWDNqOjsJUx1xCNqF7VWhp5+Oq2mRHFMb2+RUrlMs9VitlQmS8SfvDTJtr4E78nESCrH6MaNyxdKEAT8+wsv8M3Dj9OTy9KMlfUZ2DD2JOlMhlwuh3MOA8RUyPej1TJErWKAKaiDICDq1FFV8j09mBljJ04yunEjb/7nMabKNf5xKsmnR+Dht42H9/8ufhAAUK/XGT9zBjMjnU6zMDfHJ//sACvqLzM/cYzF3H2kdClKge8tXTsuAlUCPL8iifQKojaGmHNORIQoivBESCaTvHXqNGHU5Oh8mm155ROrlb989Rh9CXAGngjpTAbf95m+Os1HPvKLfPBjn2ThWJ7c+MvEOz7A1QvT5LJZPC8wa1aQVBb8oOJJIj0phQEoTVkilabT6QAwPXONwYEBwsDn7Pg4ChRC+Pp5ZUNO2HNLljiRIZ/LkkilqFarzM/Ps+/BfXzxyweQVpX8PfuIW3WynRoRHslECH6AlabMKwwiidSkB4z5q9YTn39L830rxLq7uNVq0dfXB8DExDuEiQSYYsBfnYcHhow1KWOxHZNNp7j3vvv4i8ce49DfHaYnn2egt4D4AYnRHdRO/ZAglSEZBoSpQNzF0+qtWg8w5gFHg9GdRJOnJO9jfhDYhYsXSYQhyWSCUqnE5PlJwjDEqZH2hYvlBt+cdHx8bUDOc4SZHg594xC//Csf58rUFIV8D14QYkAwupNofpr+/n4AS4DFF05LMLoD4KgHHAm27K5oo+pLvczg6jWUyxXibiTOTZxjcXGRIAiI45h0roc/fmQ/k02PJ841+MSGLHMXz/Hbn98PQKGQ59rs3HK5pZki+YEhQhQLUwSLc2iz5gdbdleAIx4wLUH4TLjrF4hefc6tXjMsqFoURQC8c3acer1OEAQ45+jv6+O3fudzfOdbh5kNi3zvbIV9t/Xx4nNPceCrX6OQz5NKJpiemVk6Ie0Il8hQvjZthd6CdH74AxfuegDxg2eA6es18qOJOz/kXLsZJGrz1ju0ijiODWDinQlMbWkJnGN00yYA7rn3Pp767j/QN/pTPH1mnp3DPTzzN1/jr7/+DQqFAsVCkStXZ0hnMphh2YFVhOVp06gdJHY94IBHlwvR7pV80NUq1jn9SsfM7EdnxvXS5cv6S/v2WSaRtOHBIQsR+8qXvrRUejtnzWbL3njjuO3f/7BtuHW97RzutfevztuXH/6cXbl8xeaqDau9/Zo2zx7XjplFp17uuFrFzOzg9QpcNI7FaiWzymzSX/ee18y5reJJpEZ46dJl+9tDh6jXa5JJZ6gsVHjoU5/ivTt2MDl5gcVqjbW3rCGbzfD666/z3Pf/manxU6ymzns3j/Iz77vLVq4b4Vr/bSLmooGhlaHBCb1wepcUB9vS0ytiZpiqh6liukmCxKtm9IoQAeH0zDVrNJoUiwVptVo454iiiJ5cjoGB/uV03Gq3qS5WqbfarOjvp12+Zp46+taMCCzZMigTd+5CvHHE88TzVG5mArAdIt4RM+tlqZAMyuWKXLx82UwVNZNCPs/AQD+tVot2q0290aDTifB9j2Qyab4n5IsrpK+3YJjFBiFQFtiDcMyM/2aDG6noer1uZqMi8qSZbe0CRAx4tXpdyqWylCsL1mw2ieJYAt8nl8taJpMhlUpKJp2xfL7HPM9TM1u6LEROYPYgMA5Lk/8vTrwZzVQ12cWq+AbuW0YzVVXn3HIzM9d9F3dZ4Pr3B1U1eRP2/d98eB0auvoWMzvchYr/AaE3yk2QWuqO+X/hVH4SngNiZt4yQsFKEdljZruBbcAIcDOej4nIUTM7IiLTNyCfdpnxuu1l+S9nakTxGeGwPQAAAABJRU5ErkJggg=='

function New-WindowFromXaml {
    param([string]$Xaml)
    $w = [Windows.Markup.XamlReader]::Parse($Xaml)
    try {
        if ($w -is [System.Windows.Window]) {
            $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
            $bmp.BeginInit()
            $bmp.StreamSource = New-Object System.IO.MemoryStream (, [Convert]::FromBase64String($script:RandysIconB64))
            $bmp.CacheOption = 'OnLoad'
            $bmp.EndInit()
            $w.Icon = $bmp
        }
    } catch {}
    $w
}

function Show-AeroDialog {
    # Styled Yes/No or OK dialog. Returns $true for Yes/OK.
    # -CountdownSeconds: live countdown; expiry = No.
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('YesNo','OK')][string]$Buttons = 'YesNo',
        [int]$CountdownSeconds = 0,
        [System.Windows.Window]$Owner
    )
    $xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="$Title" SizeToContent="Height" Width="470" MinWidth="380"
        WindowStartupLocation="CenterOwner" ResizeMode="NoResize"
        FontFamily="$($script:Th.Font)" Topmost="True">
$script:AeroResources
    <Border Background="{StaticResource AeroSky}">
        <Grid>
            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>
            <Border Grid.Row="0" Background="{StaticResource AeroBanner}" Padding="16,10">
                <Grid>
                    <TextBlock x:Name="TitleText" Foreground="$($script:Th.HeaderText)" FontSize="15" FontWeight="SemiBold"/>
                    <Border Background="{StaticResource AeroGloss}" IsHitTestVisible="False"/>
                </Grid>
            </Border>
            <TextBlock Grid.Row="1" x:Name="MsgText" Margin="18,14,18,4" TextWrapping="Wrap" FontSize="13" Foreground="$($script:Th.Text)"/>
            <StackPanel Grid.Row="2" Orientation="Horizontal" HorizontalAlignment="Right" Margin="14,10,14,14">
                <TextBlock x:Name="CountdownText" VerticalAlignment="Center" Margin="0,0,14,0" Foreground="$($script:Th.Muted)" FontSize="12"/>
                <Button x:Name="BtnYes" Style="{StaticResource AeroPrimaryButton}" MinWidth="92" Margin="0,0,10,0"/>
                <Button x:Name="BtnNo"  Style="{StaticResource AeroButton}" MinWidth="92"/>
            </StackPanel>
        </Grid>
    </Border>
</Window>
"@
    $win = New-WindowFromXaml $xaml
    if ($Owner) { $win.Owner = $Owner; $win.Topmost = $false }
    $win.FindName('TitleText').Text = $Title
    $win.FindName('MsgText').Text = $Message
    $btnYes = $win.FindName('BtnYes'); $btnNo = $win.FindName('BtnNo')
    $cd = $win.FindName('CountdownText')
    if ($Buttons -eq 'OK') {
        $btnYes.Content = 'OK'; $btnNo.Visibility = 'Collapsed'
    } else {
        $btnYes.Content = 'Yes'; $btnNo.Content = 'No'
    }
    $btnYes.Add_Click({ $win.DialogResult = $true }.GetNewClosure())
    $btnNo.Add_Click({ $win.DialogResult = $false }.GetNewClosure())

    $timer = $null
    if ($CountdownSeconds -gt 0) {
        $state = @{ Remaining = $CountdownSeconds }
        $cd.Text = "Auto-closing in $($state.Remaining)s"
        $timer = New-Object System.Windows.Threading.DispatcherTimer
        $timer.Interval = [TimeSpan]::FromSeconds(1)
        $timer.Add_Tick({
            $state.Remaining--
            if ($state.Remaining -le 0) {
                $timer.Stop()
                try { $win.DialogResult = $false } catch {}
            } else {
                $cd.Text = "Auto-closing in $($state.Remaining)s"
            }
        }.GetNewClosure())
        $timer.Start()
    }
    $result = $win.ShowDialog()
    if ($timer) { $timer.Stop() }
    return [bool]$result
}

function Invoke-HiddenExe {
    # The UI detached from its console (so Windows Terminal's lifecycle
    # cannot touch it) -- which means a plain call to a console program
    # (net.exe, taskkill.exe) makes Windows allocate a brand-new console
    # WINDOW for that child (CONFIRMED: a stray window popped up when the
    # share gate ran net.exe at the start of an Office install). Run all
    # native exes windowless instead. Returns the exit code, -1 on
    # failure to start.
    param([string]$FilePath, [string]$Arguments)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        $null = $p.Handle
        [void]$p.StandardOutput.ReadToEnd()
        [void]$p.StandardError.ReadToEnd()
        $p.WaitForExit()
        return $p.ExitCode
    } catch { return -1 }
}

# -------------------- Installer-share access gate --------------------
# Some apps (the Office family via the Odt engine; later share-based
# ports can declare NeedsShare in their specs) install from the private
# share. The gate is PLAN-DRIVEN and just-in-time: winget-only plans
# never see it; a share-touching plan first silently checks for access
# (a domain-joined tech sails through with zero prompts) and only asks
# for credentials when access is genuinely missing. Established with
# 'net use' (non-persistent), which the worker process inherits because
# it shares this logon session; dropped again when the app exits.
$script:ShareServerHosts = @('svazdfs001', '10.1.0.5')
$script:ShareMappedTo = @()

function Get-AppVariantChoices {
    # Choices for an app's Variants dropdown (e.g. the Automate agent's
    # per-site installers): the manifest Default first, then the share
    # folder's subdirectory names -- so adding a site is just adding a
    # folder, no manifest edit. A quick TCP guard keeps an unreachable
    # share from hanging menu open; unreachable just means the dropdown
    # shows the default until the share is available.
    param([hashtable]$App)
    $v = $App.Variants
    $choices = @($v.Default)
    # Seed: manifest-listed names shown even with no share access yet.
    foreach ($s in @($v.Seed)) {
        if ($s -and $s -notin $choices) { $choices += $s }
    }
    try {
        $base = [string]$v.DiscoverFrom
        if ($base -match '^\\\\([^\\]+)\\') {
            $srv = $Matches[1]
            $t = New-Object System.Net.Sockets.TcpClient
            $iar = $t.BeginConnect($srv, 445, $null, $null)
            $up = ($iar.AsyncWaitHandle.WaitOne(1500) -and $t.Connected)
            $t.Close()
            if ($up -and (Test-Path -LiteralPath $base -ErrorAction SilentlyContinue)) {
                foreach ($d in (Get-ChildItem -LiteralPath $base -Directory -ErrorAction SilentlyContinue)) {
                    if ($d.Name -notin $choices -and $d.Name -notin @($v.Exclude)) { $choices += $d.Name }
                }
            }
        }
    } catch {}
    return $choices
}

function Test-AppNeedsShare {
    param([hashtable]$App)
    foreach ($k in @('Install', 'Uninstall', 'Update')) {
        $spec = $App[$k]
        if ($spec -is [hashtable] -and ($spec.Engine -eq 'Odt' -or $spec.NeedsShare)) { return $true }
    }
    return $false
}

function Show-AeroCredentialDialog {
    param([System.Windows.Window]$Owner, [string]$Share)
    $xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Network share credentials" SizeToContent="Height" Width="470" MinWidth="380"
        WindowStartupLocation="CenterOwner" ResizeMode="NoResize"
        FontFamily="$($script:Th.Font)" Topmost="True">
$script:AeroResources
    <Border Background="{StaticResource AeroSky}">
        <Grid>
            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>
            <Border Grid.Row="0" Background="{StaticResource AeroBanner}" Padding="16,10">
                <Grid>
                    <TextBlock x:Name="TitleText" Foreground="$($script:Th.HeaderText)" FontSize="15" FontWeight="SemiBold" Text="Network share credentials"/>
                    <Border Background="{StaticResource AeroGloss}" IsHitTestVisible="False"/>
                </Grid>
            </Border>
            <TextBlock Grid.Row="1" x:Name="MsgText" Margin="18,14,18,4" TextWrapping="Wrap" FontSize="13" Foreground="$($script:Th.Text)"/>
            <StackPanel Grid.Row="2" Margin="18,8,18,0">
                <TextBlock Text="Username (DOMAIN\username):" FontSize="12" Foreground="$($script:Th.Text)" Margin="0,0,0,3"/>
                <TextBox x:Name="UserBox" AutomationProperties.Name="Username" FontSize="13" Padding="4,3"/>
            </StackPanel>
            <StackPanel Grid.Row="3" Margin="18,10,18,0">
                <TextBlock Text="Password:" FontSize="12" Foreground="$($script:Th.Text)" Margin="0,0,0,3"/>
                <PasswordBox x:Name="PassBox" AutomationProperties.Name="Password" FontSize="13" Padding="4,3"/>
            </StackPanel>
            <StackPanel Grid.Row="4" Orientation="Horizontal" HorizontalAlignment="Right" Margin="14,16,14,14">
                <Button x:Name="BtnOk" Style="{StaticResource AeroPrimaryButton}" Content="Connect" MinWidth="100" Margin="0,0,10,0" IsDefault="True"/>
                <Button x:Name="BtnCancel" Style="{StaticResource AeroButton}" Content="Cancel" MinWidth="92" IsCancel="True"/>
            </StackPanel>
        </Grid>
    </Border>
</Window>
"@
    $win = New-WindowFromXaml $xaml
    if ($Owner) { $win.Owner = $Owner; $win.Topmost = $false }
    $win.FindName('MsgText').Text = "One or more selected apps install from the private share ($Share), and this machine does not currently have access to it. Enter credentials that can read the share."
    $userBox = $win.FindName('UserBox'); $passBox = $win.FindName('PassBox')
    $userBox.Text = 'RPSINC\'   # the domain, pre-entered; caret lands after it
    $userBox.CaretIndex = $userBox.Text.Length
    $win.FindName('BtnOk').Add_Click({ $win.DialogResult = $true }.GetNewClosure())
    $win.FindName('BtnCancel').Add_Click({ $win.DialogResult = $false }.GetNewClosure())
    [void]$userBox.Focus()
    if ($win.ShowDialog()) {
        return @{ User = $userBox.Text; Password = $passBox.Password }
    }
    return $null
}

function Ensure-ShareAccess {
    # Returns $true when the installer share is reachable AND readable
    # (establishing a session connection with prompted credentials if
    # needed), $false when the tech cancels or the server is plain
    # unreachable. Called only for plans that actually touch the share.
    param([System.Windows.Window]$Owner)

    # Reachability first, with a 2s TCP cap per host: a bare Test-Path
    # against a dead host can hang this UI thread for 10-30 seconds.
    $srv = $null
    foreach ($h in $script:ShareServerHosts) {
        try {
            $t = New-Object System.Net.Sockets.TcpClient
            $iar = $t.BeginConnect($h, 445, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne(2000) -and $t.Connected) { $t.Close(); $srv = $h; break }
            $t.Close()
        } catch {}
    }
    if (-not $srv) {
        [void](Show-AeroDialog -Title 'Network share unreachable' -Buttons OK -Owner $Owner -Message ("The installer share server is not reachable from this machine at all (checked {0} on the file-sharing port). The selected apps that install from the share cannot run right now -- check the network and try again." -f ($script:ShareServerHosts -join ' and ')))
        return $false
    }
    $unc = "\\$srv\systems$"
    if (Test-Path "$unc\Software" -ErrorAction SilentlyContinue) { return $true }

    while ($true) {
        $cred = Show-AeroCredentialDialog -Owner $Owner -Share $unc
        if (-not $cred -or [string]::IsNullOrWhiteSpace($cred.User)) { return $false }
        $rc = Invoke-HiddenExe -FilePath 'net.exe' -Arguments ('use "{0}" "{1}" /user:{2} /persistent:no' -f $unc, $cred.Password, $cred.User)
        if ($rc -eq 0 -and (Test-Path "$unc\Software" -ErrorAction SilentlyContinue)) {
            $script:ShareMappedTo += $unc
            return $true
        }
        [void](Invoke-HiddenExe -FilePath 'net.exe' -Arguments ('use "{0}" /delete /y' -f $unc))
        if (-not (Show-AeroDialog -Title 'Could not connect' -Owner $Owner -Message "Connecting to $unc with those credentials did not work. Try again?")) { return $false }
    }
}

# ----------------------------- Progress -----------------------------
# Log line colors come from the active style (Set-UiTheme sets
# $script:LevelBrushes).

function Show-ProgressWindow {
    # Launches the worker, tails + colorizes the log, handles cancel and
    # the completion prompt. Blocks (via dispatcher frame) until the
    # window closes. Returns 'repeat' (back to selection) or 'exit'.
    param(
        [array]$Plan,
        [bool]$Interactive,
        [System.Windows.Window]$OwnerWindow
    )
    # The active style's colors, as a local so handlers and closures
    # in this function can read them (they cannot see $script:).
    $tc = $script:Th

    $runStamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $logFile  = Join-Path $script:LogDir "AppsDeploy_$runStamp.log"
    $jobFile  = Join-Path $script:LogDir "AppsDeploy_$runStamp.job.json"
    # A chosen alternate install method rides each step to the worker.
    foreach ($st in @($Plan)) {
        if ($st.Action -ne 'Uninstall') {
            $mth = Get-AppMethodChoice -Name ([string]$st.Name)
            if ($mth) { $st.Method = $mth }
        }
    }
    @{ Interactive = $Interactive; Steps = $Plan } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $jobFile -Encoding UTF8
    $modeNote = if ($LocalTest) { ' -- LOCAL TEST MODE (running the files in ' + $script:AppRoot + ', no GitHub involved)' } else { '' }
    Set-Content -LiteralPath $logFile -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [INFO] Log file: $logFile$modeNote" -Encoding UTF8

    $xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="RWW Apps Deploy -- Working" Width="980" Height="620" MinWidth="620" MinHeight="400"
        WindowStartupLocation="CenterOwner" FontFamily="$($script:Th.Font)">
$script:AeroResources
    <Border Background="{StaticResource AeroSky}">
        <Grid>
            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
                <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>
            <Border Grid.Row="0" Background="{StaticResource AeroBanner}" Padding="20,12">
                <Grid>
                    <StackPanel>
                        <TextBlock x:Name="HeaderText" Text="Starting..." Foreground="$($script:Th.HeaderText)" FontSize="17" FontWeight="SemiBold"/>
                        <TextBlock x:Name="SubHeaderText" Foreground="$($script:Th.HeaderSub)" FontSize="12" Margin="0,2,0,0" Text=""/>
                    </StackPanel>
                    <Border Background="{StaticResource AeroGloss}" IsHitTestVisible="False"/>
                </Grid>
            </Border>
            <Border Grid.Row="1" Margin="12,10,12,4" CornerRadius="8" Background="$($script:Th.LogBg)" BorderBrush="$($script:Th.LogBorder)" BorderThickness="1" Padding="6">
                <RichTextBox x:Name="LogBox" IsReadOnly="True" Background="Transparent" BorderThickness="0"
                             VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled"
                             FontFamily="$($script:Th.MonoFont)" FontSize="12.5" Foreground="$($script:Th.LogInfo)" IsUndoEnabled="False"/>
            </Border>
            <Border Grid.Row="2" Padding="14,8">
                <Grid>
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <TextBlock Grid.Column="0" x:Name="FooterText" FontSize="12" Foreground="$($script:Th.Muted)" TextWrapping="Wrap" VerticalAlignment="Center"
                               Text="Closing this window (X or Alt+F4) cancels the step currently running."/>
                    <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center" Margin="12,0,0,0">
                        <Grid Width="17" Height="17" VerticalAlignment="Center" Margin="0,0,7,0">
                            <Ellipse x:Name="PulseHalo" Opacity="0.5"/>
                            <Ellipse x:Name="PulseDot" Width="11" Height="11"/>
                        </Grid>
                        <TextBlock x:Name="StatusText" FontSize="12" Foreground="$($script:Th.Muted)" VerticalAlignment="Center"/>
                    </StackPanel>
                    <StackPanel Grid.Column="2" x:Name="CompletePanel" Orientation="Horizontal" Visibility="Collapsed" VerticalAlignment="Center" Margin="14,0,0,0">
                        <TextBlock x:Name="CdText" FontSize="12" Foreground="$($script:Th.Muted)" VerticalAlignment="Center" Margin="0,0,12,0"/>
                        <TextBlock Text="Install or uninstall anything else?" FontSize="13" FontWeight="SemiBold" Foreground="$($script:Th.TextStrong)" VerticalAlignment="Center" Margin="0,0,10,0"/>
                        <Button x:Name="BtnMoreYes" Style="{StaticResource AeroPrimaryButton}" Content="Yes" MinWidth="80" Margin="0,0,10,0"/>
                        <Button x:Name="BtnMoreNo" Style="{StaticResource AeroButton}" Content="No" MinWidth="80"/>
                    </StackPanel>
                    <StackPanel Grid.Column="2" x:Name="RetryPanel" Orientation="Horizontal" Visibility="Collapsed" VerticalAlignment="Center" Margin="14,0,0,0">
                        <TextBlock x:Name="RetryCdText" FontSize="12" Foreground="$($script:Th.Muted)" VerticalAlignment="Center" Margin="0,0,12,0"/>
                        <TextBlock x:Name="RetryText" Text="Try again?" FontSize="13" FontWeight="SemiBold" Foreground="$($script:Th.TextStrong)" VerticalAlignment="Center" Margin="0,0,10,0"/>
                        <Button x:Name="BtnRetryYes" Style="{StaticResource AeroPrimaryButton}" Content="Yes" MinWidth="80" Margin="0,0,10,0"/>
                        <Button x:Name="BtnRetryNo" Style="{StaticResource AeroButton}" Content="No" MinWidth="80"/>
                    </StackPanel>
                </Grid>
            </Border>
        </Grid>
    </Border>
</Window>
"@
    $win = New-WindowFromXaml $xaml
    $win.Title += $script:TitleSuffix
    # Local copies for use inside GetNewClosure'd handlers below --
    # $script: variables resolve to the closure's own module scope (i.e.
    # $null) inside those, same bug as the Selection window's Proceed
    # handler. Locals are captured reliably.
    $psExe = $script:PsExe
    $workerPath = $script:WorkerPath
    $header = $win.FindName('HeaderText'); $sub = $win.FindName('SubHeaderText')
    $logBox = $win.FindName('LogBox');     $footer = $win.FindName('FooterText')
    $doc = New-Object System.Windows.Documents.FlowDocument
    # PageWidth left at its NaN default ON PURPOSE: that makes the
    # FlowDocument wrap long lines to the control's current width and
    # re-flow live as the window is resized. (A fixed PageWidth was what
    # forced the horizontal scrollbar techs had to chase.)
    $para = New-Object System.Windows.Documents.Paragraph
    $para.Margin = '0'; $para.LineHeight = 17
    $doc.Blocks.Add($para)
    $logBox.Document = $doc

    # --- Launch the worker: its own process, hidden window, no ties. ---
    $workerArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$workerPath`" -JobFile `"$jobFile`" -LogFile `"$logFile`" -ManifestPath `"$ManifestPath`""
    # CreateNoWindow, NOT -WindowStyle Hidden: a hidden console is still
    # hosted (by Windows Terminal on Win11), which tied the worker's fate
    # to Terminal's own install/uninstall. CREATE_NO_WINDOW allocates a
    # console with no window at all -- no host, no tie.
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $psExe
    $psi.Arguments = $workerArgs
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $worker = [System.Diagnostics.Process]::Start($psi)
    $null = $worker.Handle

    $completePanel = $win.FindName('CompletePanel')
    $cdText        = $win.FindName('CdText')
    $btnMoreYes    = $win.FindName('BtnMoreYes')
    $btnMoreNo     = $win.FindName('BtnMoreNo')
    $statusText    = $win.FindName('StatusText')
    $pulseDot      = $win.FindName('PulseDot')
    $retryPanel    = $win.FindName('RetryPanel')
    $retryCdText   = $win.FindName('RetryCdText')
    $retryText     = $win.FindName('RetryText')
    $btnRetryYes   = $win.FindName('BtnRetryYes')
    $btnRetryNo    = $win.FindName('BtnRetryNo')

    # Liveness dot: cycles blue/grey/green while the run is active, solid
    # green on success, solid red on failure. This is a pure UI-process
    # animation -- the UI does no install work, so install load cannot
    # starve it (the v1 freeze class). And if the UI itself ever hung,
    # the dot stopping is an honest signal, not a lie.
    # Crisp dot + a separate blurred halo ellipse BEHIND it: a glow
    # effect applied to the dot itself blurred its edge (real tech
    # feedback); a stand-alone halo keeps the dot razor sharp.
    $pulseHalo  = $win.FindName('PulseHalo')
    $pulseBrush = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color][System.Windows.Media.ColorConverter]::ConvertFromString($tc.PulseRun))
    $haloBrush  = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color][System.Windows.Media.ColorConverter]::ConvertFromString($tc.PulseRun))
    $haloBlur   = New-Object System.Windows.Media.Effects.BlurEffect
    $haloBlur.Radius = 5
    $pulseDot.Fill    = $pulseBrush
    $pulseHalo.Fill   = $haloBrush
    $pulseHalo.Effect = $haloBlur
    $setDot = {
        param([string]$Mode)
        $fillProp = [System.Windows.Media.SolidColorBrush]::ColorProperty
        if ($Mode -eq 'working') {
            $anim = New-Object System.Windows.Media.Animation.ColorAnimationUsingKeyFrames
            foreach ($kf in @(@($tc.PulseRun, 0.0), @($tc.PulseIdle, 1.0), @($tc.PulseGood, 2.0), @($tc.PulseIdle, 3.0), @($tc.PulseRun, 4.0))) {
                $col = [System.Windows.Media.Color][System.Windows.Media.ColorConverter]::ConvertFromString($kf[0])
                $kt  = [System.Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromSeconds($kf[1]))
                [void]$anim.KeyFrames.Add((New-Object System.Windows.Media.Animation.LinearColorKeyFrame($col, $kt)))
            }
            $anim.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
            $pulseBrush.BeginAnimation($fillProp, $anim)
            $haloBrush.BeginAnimation($fillProp, $anim)
        } else {
            $hex = if ($Mode -eq 'ok') { $tc.DoneOk } else { $tc.DoneFail }
            $col = [System.Windows.Media.Color][System.Windows.Media.ColorConverter]::ConvertFromString($hex)
            $pulseBrush.BeginAnimation($fillProp, $null)
            $haloBrush.BeginAnimation($fillProp, $null)
            $pulseBrush.Color = $col
            $haloBrush.Color = $col
        }
    }
    & $setDot 'working'

    $state = @{
        Done          = $false
        CdRemaining   = 0
        DoneCode      = 0
        CurrentApp    = ''
        CurrentAction = 'Install'
        ReadPos       = 0
        TailBuffer    = ''
        Cancelled     = $false
        SweepProc     = $null
        SweepDeadline = $null
        AllowClose    = $false
        Outcome       = 'exit'
        OkCount       = 0
        FailCount     = 0
        Finished      = $false
        ExitSeenAt    = $null
        RunStart      = (Get-Date)
        LastOutputAt  = (Get-Date)
        AskId         = 0
        RestartApps   = ''
        AskRemaining  = 0
    }

    # "Another installation is in progress -- try again?" The worker asks
    # with an ::ASK:: line and waits; the answer goes back as a small
    # file next to the log. Inline bar, not a modal dialog, for the same
    # reason as the completion bar: the log stays selectable. Ten minutes
    # of no answer tells the worker to try once on its own (AUTO).
    $askTimer = New-Object System.Windows.Threading.DispatcherTimer
    $askTimer.Interval = [TimeSpan]::FromSeconds(1)
    $answerAsk = {
        param([string]$Answer)
        $askTimer.Stop()
        $retryPanel.Visibility = 'Collapsed'
        if ($state.AskId -gt 0) {
            try { Set-Content -LiteralPath ($logFile + '.retry') -Value ('{0}:{1}' -f $state.AskId, $Answer) -Encoding ASCII } catch {}
            $state.AskId = 0
        }
    }
    $askTimer.Add_Tick({
        $state.AskRemaining--
        if ($state.AskRemaining -le 0) {
            & $answerAsk 'AUTO'
        } else {
            $retryCdText.Text = ('Trying again automatically in {0}:{1:00}' -f [int][math]::Floor($state.AskRemaining / 60), ($state.AskRemaining % 60))
        }
    }.GetNewClosure())
    $btnRetryYes.Add_Click({ & $answerAsk 'YES' }.GetNewClosure())
    $btnRetryNo.Add_Click({ & $answerAsk 'NO' }.GetNewClosure())

    $appendLine = {
        param([string]$line)
        if ($line -match '^::STEP::(\d+)/(\d+)::(.+?)::(Install|Uninstall|Update|Repair)$') {
            $verb = switch ($Matches[4]) { 'Install' { 'Installing' } 'Update' { 'Updating' } 'Repair' { 'Repairing' } default { 'Uninstalling' } }
            $state.CurrentApp = $Matches[3]
            $state.CurrentAction = $Matches[4]
            $header.Text = "${verb}: $($Matches[3])"
            $sub.Text = "Step $($Matches[1]) of $($Matches[2])"
            return
        }
        if ($line -match '^::RESULT::(.+?)::(OK|FAILED)$') {
            if ($Matches[2] -eq 'OK') { $state.OkCount++ } else { $state.FailCount++ }
            return
        }
        if ($line -match '^::DONE::(\d+)$') {
            $state.Done = $true
            $state.DoneCode = [int]$Matches[1]
            return
        }
        if ($line -match '^::RESTART::(.+)$') {
            $state.RestartApps = $Matches[1]
            return
        }
        if ($line -match '^::ASK::(\d+)::(.+)$') {
            $state.AskId = [int]$Matches[1]
            $state.AskRemaining = 600
            $header.Text = 'Waiting: another installation is in progress'
            $retryText.Text = "Try $($Matches[2]) again?"
            $retryCdText.Text = 'Trying again automatically in 10:00'
            $retryPanel.Visibility = 'Visible'
            $askTimer.Start()
            return
        }
        $brushKey = 'INFO'
        if     ($line -match '\[ERROR\]')   { $brushKey = 'ERROR' }
        elseif ($line -match '\[WARN\]')    { $brushKey = 'WARN' }
        elseif ($line -match '\[SUCCESS\]') { $brushKey = 'SUCCESS' }
        elseif ($line -match '\[CMD\]')     { $brushKey = 'CMD' }
        $run = New-Object System.Windows.Documents.Run($line)
        $run.Foreground = New-Object System.Windows.Media.SolidColorBrush(
            [System.Windows.Media.ColorConverter]::ConvertFromString($script:LevelBrushes[$brushKey]))
        if ($brushKey -in @('ERROR','SUCCESS')) { $run.FontWeight = 'SemiBold' }
        $para.Inlines.Add($run)
        $para.Inlines.Add((New-Object System.Windows.Documents.LineBreak))
        $logBox.ScrollToEnd()
    }

    $uiLog = {
        # UI-originated events go to the SAME file, so the on-disk log is
        # the complete record, then render via the normal pipeline.
        param([string]$Message, [string]$Level)
        $line = "[{0}] [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
        try { Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8 } catch { & $appendLine $line }
    }

    $pumpLog = {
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
            $state.LastOutputAt = Get-Date
            $text = $state.TailBuffer + [System.Text.Encoding]::UTF8.GetString($buf)
            $parts = $text -split "`r?`n", -1
            $state.TailBuffer = $parts[-1]   # keep any partial last line
            for ($k = 0; $k -lt $parts.Count - 1; $k++) {
                if ($parts[$k].Length -gt 0) { & $appendLine $parts[$k] }
            }
        } catch {}
    }

    # Countdown for the inline completion bar. Deliberately NOT a modal
    # dialog: a modal child blocks its owner, which made the log pane
    # unselectable until the prompt was answered (real tech complaint --
    # they could not copy the error text out). Ten minutes of no answer
    # counts as YES (back to the menu); the menu's own 30-minute idle
    # timer is the final cleanup for a forgotten session.
    $cdTimer = New-Object System.Windows.Threading.DispatcherTimer
    $cdTimer.Interval = [TimeSpan]::FromSeconds(1)
    $cdTimer.Add_Tick({
        $state.CdRemaining--
        if ($state.CdRemaining -le 0) {
            $cdTimer.Stop()
            # No answer counts as YES: return to the menu. The menu's own
            # 30-minute idle timer is what finally closes a forgotten app.
            $state.Outcome = 'repeat'
            $state.AllowClose = $true
            $win.Close()
        } else {
            $cdText.Text = ('Returning to the menu in {0}:{1:00}' -f [int][math]::Floor($state.CdRemaining / 60), ($state.CdRemaining % 60))
        }
    }.GetNewClosure())

    $btnMoreYes.Add_Click({
        $cdTimer.Stop()
        $state.Outcome = 'repeat'
        $state.AllowClose = $true
        $win.Close()
    }.GetNewClosure())
    $btnMoreNo.Add_Click({
        $cdTimer.Stop()
        $state.Outcome = 'exit'
        $state.AllowClose = $true
        $win.Close()
    }.GetNewClosure())

    $finishUp = {
        # Normal completion path (::DONE:: seen, or worker died).
        if ($state.Finished) { return }
        $state.Finished = $true
        $askTimer.Stop(); $retryPanel.Visibility = 'Collapsed'; $state.AskId = 0
        $header.Text = if ($state.DoneCode -eq 0) { 'All changes completed successfully.' } else { 'Finished with failures -- review the log above.' }
        $sub.Text = "$($state.OkCount) succeeded, $($state.FailCount) failed"
        if ($state.RestartApps) {
            $sub.Text += "  --  RESTART NEEDED to finish: $($state.RestartApps)"
            if ($state.DoneCode -eq 0) { $header.Text = 'All changes completed -- restart this PC to finish.' }
        }
        $footer.Text = "Full log: $logFile"
        & $setDot ($(if ($state.DoneCode -eq 0 -and $state.FailCount -eq 0) { 'ok' } else { 'fail' }))
        $el = (Get-Date) - $state.RunStart
        $statusText.Text = ('Finished in {0}:{1:00}' -f [int][math]::Floor($el.TotalMinutes), $el.Seconds)
        $state.CdRemaining = 600
        $cdText.Text = ('Returning to the menu in {0}:{1:00}' -f [int][math]::Floor($state.CdRemaining / 60), ($state.CdRemaining % 60))
        $completePanel.Visibility = 'Visible'
        $cdTimer.Start()
    }

    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(200)
    $timer.Add_Tick({
        if (-not $state.Finished) {
            $el  = (Get-Date) - $state.RunStart
            $ago = ((Get-Date) - $state.LastOutputAt).TotalSeconds
            $agoTxt = if ($ago -lt 3) { 'just now' }
                      elseif ($ago -lt 60) { ('{0}s ago' -f [int]$ago) }
                      else { ('{0}m {1:00}s ago' -f [int][math]::Floor($ago / 60), ([int]$ago % 60)) }
            $statusText.Text = ('{0}:{1:00} elapsed   |   last output {2}' -f [int][math]::Floor($el.TotalMinutes), $el.Seconds, $agoTxt)
        }
        & $pumpLog

        if ($state.Cancelled) {
            # Cancel path: waiting (non-blocking) for the cleanup sweep.
            $sweep = $state.SweepProc
            $sweepDone = (-not $sweep) -or $sweep.HasExited -or ((Get-Date) -gt $state.SweepDeadline)
            if ($sweepDone) {
                if ($sweep -and -not $sweep.HasExited) {
                    [void](Invoke-HiddenExe -FilePath 'taskkill.exe' -Arguments "/PID $($sweep.Id) /T /F")
                    & $uiLog "Cleanup sweep exceeded its 5-minute budget and was stopped." 'WARN'
                }
                $timer.Stop()
                & $pumpLog
                $state.Outcome = 'repeat'
                $state.AllowClose = $true
                $win.Close()
            }
            return
        }

        if ($state.Done) {
            $timer.Stop()
            & $finishUp
            return
        }
        if ($worker.HasExited) {
            # Grace window before declaring the worker dead: its final
            # ::DONE:: write and its process exit race our 200ms ticks
            # (CONFIRMED: a fully successful run got flagged 'ended
            # unexpectedly' because the exit was observed one tick before
            # the DONE line was read). Keep pumping briefly; the Done
            # branch above wins the moment the line arrives.
            if (-not $state.ExitSeenAt) { $state.ExitSeenAt = Get-Date; return }
            if (((Get-Date) - $state.ExitSeenAt).TotalSeconds -lt 3) { return }
            # Worker genuinely died without finishing -- surface it honestly.
            $timer.Stop()
            & $uiLog "The worker process ended unexpectedly (exit $($worker.ExitCode)) without finishing the run." 'ERROR'
            & $pumpLog
            $state.Done = $true; $state.DoneCode = 1
            & $finishUp
        }
    }.GetNewClosure())

    $win.Add_Closing({
        param($s, $e)
        if ($state.AllowClose) { return }
        $e.Cancel = $true
        if ($state.Cancelled) { return }   # sweep in progress; closes itself when done
        if ($state.Done -or $state.Finished) {
            # Run already over, completion bar showing: X means No.
            $cdTimer.Stop()
            $state.Outcome = 'exit'
            $e.Cancel = $false
            return
        }

        # Mid-run close (X / Alt+F4): confirm, then cancel.
        $inflight = if ($state.CurrentApp) { "'$($state.CurrentApp)'" } else { 'the current step' }
        $sure = Show-AeroDialog -Title 'Cancel the install?' -Owner $win -Message "Are you sure you want to cancel the install?`n`n$inflight will be stopped and cleaned up. Finished steps stay as they are."
        if (-not $sure) { return }

        $state.Cancelled = $true
        $askTimer.Stop(); $retryPanel.Visibility = 'Collapsed'; $state.AskId = 0
        $header.Text = 'Cancelling...'
        $sub.Text = 'Stopping the current step and cleaning up'
        $footer.Text = "Full log: $logFile"
        & $uiLog "CANCELLED by the user during $inflight -- stopping the worker and its child processes." 'WARN'
        [void](Invoke-HiddenExe -FilePath 'taskkill.exe' -Arguments "/PID $($worker.Id) /T /F")

        if ($state.CurrentApp) {
            & $uiLog "Starting best-effort cleanup sweep for '$($state.CurrentApp)' (an interrupted MSI already rolled itself back; this catches the rest)." 'INFO'
            # A cancelled Update or Repair can't be rolled back -- the
            # sweep re-runs the installer instead (repair by reinstall).
            $sweepAct = if ($state.CurrentAction -in @('Update', 'Repair')) { 'Install' } else { 'Uninstall' }
            $sweepArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$workerPath`" -CleanupApp `"$($state.CurrentApp)`" -CleanupAction $sweepAct -LogFile `"$logFile`" -ManifestPath `"$ManifestPath`""
            $spsi = New-Object System.Diagnostics.ProcessStartInfo
            $spsi.FileName = $psExe
            $spsi.Arguments = $sweepArgs
            $spsi.UseShellExecute = $false
            $spsi.CreateNoWindow = $true   # no hosted console (see worker launch)
            $state.SweepProc = [System.Diagnostics.Process]::Start($spsi)
            $null = $state.SweepProc.Handle
            $state.SweepDeadline = (Get-Date).AddMinutes(5)
        } else {
            $state.SweepDeadline = Get-Date   # nothing in flight: close on next tick
        }
        # Window stays open, timer keeps streaming the sweep's log lines;
        # the tick handler closes us when the sweep finishes.
    }.GetNewClosure())

    # Dim + freeze the Selection window's CONTENT (title bar stays live,
    # so it can still be moved/resized -- the reason this is modeless).
    if ($OwnerWindow) {
        $win.Owner = $OwnerWindow
        $OwnerWindow.Opacity = 0.55
        if ($OwnerWindow.Content) { $OwnerWindow.Content.IsEnabled = $false }
    }

    $timer.Start()
    Wait-WindowClosed -Window $win
    $timer.Stop()

    if ($OwnerWindow) {
        $OwnerWindow.Opacity = 1.0
        if ($OwnerWindow.Content) { $OwnerWindow.Content.IsEnabled = $true }
        try { [void]$OwnerWindow.Activate() } catch {}
    }
    if (-not $worker.HasExited) { [void](Invoke-HiddenExe -FilePath 'taskkill.exe' -Arguments "/PID $($worker.Id) /T /F") }
    return $state.Outcome
}

# ----------------------------- Selection -----------------------------
function Show-SelectionWindow {
    # The active style's colors, as a local so handlers and closures
    # in this function can read them (they cannot see $script:).
    $tc = $script:Th
    # The app's main loop lives INSIDE this window: Proceed opens the
    # modeless Progress window over it; on 'repeat' the checkboxes are
    # re-scanned in place and the same window carries on. Returns when
    # the app should exit.

    $xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="RWW Apps Deploy" Width="880" Height="760" MinWidth="560" MinHeight="420"
        WindowStartupLocation="CenterScreen" FontFamily="$($script:Th.Font)">
$script:AeroResources
    <Border Background="{StaticResource AeroSky}">
        <Grid>
            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
                <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>
            <Border Grid.Row="0" Background="{StaticResource AeroBanner}" Padding="20,14">
                <Grid>
                    <StackPanel Margin="0,0,350,0">
                        <TextBlock Text="RWW Apps Deploy" Foreground="$($script:Th.HeaderText)" FontSize="21" FontWeight="SemiBold"/>
                        <TextBlock Foreground="$($script:Th.HeaderSub)" FontSize="12.5" Margin="0,3,0,0" TextWrapping="Wrap"
                                   Text="Checked = installed (or will be). Unchecked = not installed (or will be removed). Boxes start matching this machine's current state."/>
                    </StackPanel>
                    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Top">
                        <TextBlock Text="Profile:" Foreground="$($script:Th.HeaderText)" FontSize="12" VerticalAlignment="Center" Margin="0,0,6,0"/>
                        <ComboBox x:Name="ProfileCombo" AutomationProperties.Name="Profile" MinWidth="150" FontSize="12" VerticalAlignment="Center" Margin="0,0,10,0"
                                  ToolTip="Pre-selects the apps that make up a machine type. It only CHECKS boxes -- nothing is unchecked, and you can still adjust before Proceed."/>
                        <Button x:Name="BtnRescan" Style="{StaticResource AeroButton}" Content="Rescan" MinWidth="84"
                                ToolTip="Re-runs every app's detection right now and resets the checkboxes to this machine's current state (clears any pending selections and the profile)."/>
                    </StackPanel>
                    <Border Background="{StaticResource AeroGloss}" IsHitTestVisible="False"/>
                </Grid>
            </Border>
            <ScrollViewer x:Name="ListScroll" Grid.Row="1" VerticalScrollBarVisibility="Auto" Margin="14,12,14,6">
                <StackPanel x:Name="CategoryPanel"/>
            </ScrollViewer>
            <Border Grid.Row="2" BorderThickness="0,1,0,0" BorderBrush="$($script:Th.CardBorder)" Padding="14,10" Background="$($script:Th.FooterBg)">
                <Grid>
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <StackPanel Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center" Margin="0,0,14,0">
                        <TextBlock Text="Style:" FontSize="11.5" Foreground="$($script:Th.Faint)" VerticalAlignment="Center" Margin="0,0,6,0"/>
                        <ComboBox x:Name="StyleCombo" AutomationProperties.Name="Style" Width="118" FontSize="11.5" VerticalAlignment="Center"
                                  ToolTip="The look of these windows. RANDYS and RANDYS Dark are the company style in light and dark; Frutiger Aero is the original blue look. The choice is remembered on this computer."/>
                    </StackPanel>
                    <TextBlock Grid.Column="1" x:Name="VerText" FontSize="11.5" Foreground="$($script:Th.Faint)" VerticalAlignment="Center"/>
                    <TextBlock Grid.Column="2" x:Name="IdleText" FontSize="12" Foreground="$($script:Th.Muted)" VerticalAlignment="Center" HorizontalAlignment="Right" Margin="0,0,14,0"/>
                    <Button Grid.Column="3" x:Name="BtnQuit" Style="{StaticResource AeroButton}" Content="Cancel" MinWidth="100" Margin="0,0,10,0"/>
                    <Button Grid.Column="4" x:Name="BtnProceed" Style="{StaticResource AeroPrimaryButton}" Content="Proceed" MinWidth="130"/>
                </Grid>
            </Border>
        </Grid>
    </Border>
</Window>
"@
    $win = New-WindowFromXaml $xaml
    # Reopened by the Style dropdown: take over the previous window's
    # place on screen and everything it knew (see the end of this
    # function), so the change of style looks like a repaint, with no
    # rescan and no lost selections.
    $carryIn = $script:MenuCarry
    $script:MenuCarry = $null
    if ($carryIn) {
        try {
            $win.WindowStartupLocation = 'Manual'
            $win.Left = $carryIn.Left; $win.Top = $carryIn.Top
            $win.Width = $carryIn.Width; $win.Height = $carryIn.Height
            if ($carryIn.Maximized) { $win.WindowState = 'Maximized' }
        } catch {}
        # The previous window is still showing underneath; close it the
        # moment this one has been drawn.
        $oldWin = $carryIn.OldWindow
        if ($oldWin) { $win.Add_ContentRendered({ try { $oldWin.Close() } catch {} }.GetNewClosure()) }
    }
    $win.Title += $script:TitleSuffix
    $panel  = $win.FindName('CategoryPanel')
    # The old global 'Interactive installers' toggle is gone: per-row
    # wrench buttons carry interactivity now, one app at a time.

    # 30-minute idle timer for the whole app: if nobody clicks Proceed
    # for this long, the menu was forgotten -- close completely. The
    # countdown is VISIBLE in the bottom bar (same style as the Progress
    # window's), ticking every second. Touching any checkbox restarts it,
    # so it cannot fire under an actively-working tech. Stopped during a
    # run; restarted on every return to the menu.
    $idleText  = $win.FindName('IdleText')
    $idleState = @{ Remaining = 1800 }
    $idleTimer = New-Object System.Windows.Threading.DispatcherTimer
    $idleTimer.Interval = [TimeSpan]::FromSeconds(1)
    $idleTimer.Add_Tick({
        $idleState.Remaining--
        if ($idleState.Remaining -le 0) {
            $idleTimer.Stop()
            $win.Close()
        } else {
            $idleText.Text = ('Auto-closing in {0}:{1:00}' -f [int][math]::Floor($idleState.Remaining / 60), ($idleState.Remaining % 60))
        }
    }.GetNewClosure())
    # Plain scriptblock (runs in this function's scope): reset + restart
    # the countdown and refresh the bar text immediately.
    $restartIdle = {
        $idleState.Remaining = 1800
        $idleText.Text = ('Auto-closing in {0}:{1:00}' -f [int][math]::Floor($idleState.Remaining / 60), ($idleState.Remaining % 60))
        $idleTimer.Stop()
        $idleTimer.Start()
    }

    $checkboxes    = @{}
    $methodButtons = @{}   # app name -> the row's install-method arrow button
    # Install-method dropdown changed. A plain scriptblock on purpose:
    # the row's closure only calls this, and everything here resolves
    # at call time (the later-defined refresh blocks, manifest functions).
    $applyMethod = {
        param([string]$mName, [string]$mPick)
        $mApp = $appsAll | Where-Object { $_.Name -eq $mName } | Select-Object -First 1
        if (-not $mApp) { return }
        Set-AppMethodChoice -Name $mName -Method $mPick
        # The method decides whether this tool can update the app and
        # which version counts as newest: drop anything queued on the
        # old method and redraw the row.
        $updateQueue[$mName] = $false
        $updateTarget[$mName] = $null
        $verListState[$mName] = 'none'
        $verChoices[$mName] = @()
        $verCombos[$mName].Visibility = 'Collapsed'
        $mUpd = $updateButtons[$mName]
        if ($mUpd.IsChecked) { $mUpd.IsChecked = $false }
        $mUpd.Visibility = if ($baseline[$mName] -and $checkboxes[$mName].IsChecked -and (Test-AppUpdatable $mApp)) { 'Visible' } else { 'Collapsed' }
        # The arrow button is lit while an alternate method is chosen,
        # since the button itself shows no text.
        $mBtnNow = $methodButtons[$mName]
        if ($mBtnNow) {
            $mDefault = @(Get-AppMethodNames $mApp)[0]
            $mAlt = Get-AppMethodChoice -Name $mName
            $mBtnNow.IsChecked = [bool]$mAlt
            $mBtnNow.ToolTip = if ($mAlt) { "Install method: $mAlt (the default is $mDefault). Click to change." } else { "Install method: $mDefault (default). Click to change." }
        }
        & $refreshVersions
        & $startLatestLookup
        & $restartIdle
    }
    # The arrow button was clicked: drop a small menu under it listing
    # the method in use first, then the default, then any others. Built
    # at click time so it always reflects the current choice.
    $showMethodMenu = {
        param([string]$mName)
        $mApp = $appsAll | Where-Object { $_.Name -eq $mName } | Select-Object -First 1
        $mBtnNow = $methodButtons[$mName]
        if (-not $mApp -or -not $mBtnNow) { return }
        $mNames = @(Get-AppMethodNames $mApp)
        $mDefault = $mNames[0]
        $mCur = Get-AppMethodChoice -Name $mName
        if (-not $mCur) { $mCur = $mDefault }
        # The click flipped the toggle; put it back to what is true.
        $mBtnNow.IsChecked = ($mCur -ne $mDefault)
        $mOrder = @($mCur)
        if ($mDefault -ne $mCur) { $mOrder += $mDefault }
        $mRest = @($mNames | Where-Object { $_ -notin $mOrder })
        $menu = New-Object System.Windows.Controls.ContextMenu
        $am = $applyMethod   # local copy for the item closures below
        $appForItem = $mName
        foreach ($nm in ($mOrder + $mRest)) {
            if ($mRest.Count -gt 0 -and $nm -eq $mRest[0]) { [void]$menu.Items.Add((New-Object System.Windows.Controls.Separator)) }
            $tags = @()
            if ($nm -eq $mCur) { $tags += 'current' }
            if ($nm -eq $mDefault) { $tags += 'default' }
            $mi = New-Object System.Windows.Controls.MenuItem
            $mi.Header = if ($tags.Count -gt 0) { '{0}  ({1})' -f $nm, ($tags -join ', ') } else { $nm }
            $mi.IsChecked = ($nm -eq $mCur)
            $pick = $nm
            $mi.Add_Click({ & $am $appForItem $pick }.GetNewClosure())
            [void]$menu.Items.Add($mi)
        }
        $menu.PlacementTarget = $mBtnNow
        $menu.Placement = 'Bottom'
        $menu.IsOpen = $true
        & $restartIdle
    }
    $variantSelections = @{}
    $variantCombos = @{}
    # Early local copies of manifest data for scriptblocks invoked from
    # closures ($script: resolves to $null there -- closure rule).
    $appsAll = @($script:AppManifest)
    $profilesAll = @($script:Profiles)

    $profileCombo = $win.FindName('ProfileCombo')
    # Style dropdown: picking another style ends this window's loop; the
    # main loop applies the style and draws a new menu window in the
    # same place with the same state, which then closes this one.
    $uiFlags = @{ Restyle = '' }
    $styleCombo = $win.FindName('StyleCombo')
    foreach ($tn in $script:ThemeOrder) { [void]$styleCombo.Items.Add($tn) }
    $styleCombo.SelectedItem = $script:ThemeName
    $styleNow = $script:ThemeName
    $styleCombo.Add_SelectionChanged({
        $pickStyle = [string]$styleCombo.SelectedItem
        if ($pickStyle -and $pickStyle -ne $styleNow) {
            $uiFlags.Restyle = $pickStyle
            # Where the window is and how far the list is scrolled, read
            # while it is still open.
            $uiFlags.Maximized = ($win.WindowState -eq 'Maximized')
            $rb0 = $win.RestoreBounds
            $uiFlags.Left = $rb0.Left; $uiFlags.Top = $rb0.Top; $uiFlags.Width = $rb0.Width; $uiFlags.Height = $rb0.Height
            $uiFlags.Scroll = $win.FindName('ListScroll').VerticalOffset
            # End this window's wait but leave it on screen: the new
            # window closes it once it has drawn itself on top.
            $uiFlags.Frame.Continue = $false
        }
    }.GetNewClosure())
    [void]$profileCombo.Items.Add('(no profile)')
    foreach ($p in $profilesAll) { [void]$profileCombo.Items.Add([string]$p.Name) }
    $profileCombo.SelectedIndex = 0
    $baseline      = @{}
    $stateLabels   = @{}
    $pendingLabels = @{}
    $wrenchQueue   = @{}   # app name -> $true while the row's wrench is lit (run interactively / repair)
    $wrenchButtons = @{}
    # Per-row Update toggle (replaced the old 'Update installed apps'
    # button -- Aaron's call after using the tool on a remote machine:
    # updating should be chosen app by app, like repair).
    $updateQueue   = @{}   # app name -> $true while the row's Update toggle is lit
    $updateButtons = @{}
    # Versions, shown on every row so a tech can judge at a glance:
    # installed (read locally at scan time) and latest (from winget's
    # published index, fetched on a background thread).
    $verLabels     = @{}   # app name -> the 'latest ...' TextBlock
    $installedVer  = @{}   # app name -> installed version string or $null
    $latestVer     = @{}   # winget package id -> newest published version
    $latestState   = @{ Ps = $null; Async = $null }
    $verText       = $win.FindName('VerText')
    $arrow         = [string][char]0x2192   # built at runtime: this file stays pure ASCII

    # Update-target dropdown (Aaron's call: an update goes to the NEWEST
    # version by default, but the tech can pick any newer version to
    # stop at). It appears on a row when its Update toggle is lit, and
    # its list is fetched from winget on a background thread the first
    # time -- 'Latest' is selectable immediately either way.
    $verCombos     = @{}   # app name -> the row's version ComboBox
    $verChoices    = @{}   # app name -> every newer version winget publishes (@{ Version; Id })
    $verShown      = @{}   # app name -> the entries listed after 'Latest', in dropdown order
    $verListState  = @{}   # app name -> 'none' | 'loading' | 'done' | 'failed'
    $verListNote   = @{}   # app name -> why the list could not be loaded
    $updateTarget  = @{}   # app name -> the chosen @{ Version; Id }, or $null for Latest
    $verJobs       = @{}   # app name -> @{ Ps; Async } while its list loads
    $verListScript = "param([string[]]`$Ids)`nfunction Get-WingetVersionList {`n" + ${function:Get-WingetVersionList}.ToString() + "`n}`nGet-WingetVersionList -Ids `$Ids"

    # (Re)builds one row's dropdown: 'Latest (x)' first, then the other
    # newer versions, newest first. Always leaves 'Latest' selected.
    $fillVerCombo = {
        param($n)
        $combo = $verCombos[$n]
        if (-not $combo) { return }
        $fApp = $appsAll | Where-Object { $_.Name -eq $n } | Select-Object -First 1
        $fId = if ($fApp) { Get-AppLatestId $fApp } else { $null }
        $fLatest = if ($fId) { [string]$latestVer[$fId] } else { '' }
        $shown = @(@($verChoices[$n]) | Where-Object { $_ -and ([string]$_.Version -ne $fLatest) })
        $verShown[$n] = $shown
        $combo.Tag = 'filling'   # tells the SelectionChanged handler to stand down
        $combo.Items.Clear()
        [void]$combo.Items.Add($(if ($fLatest) { "Latest ($fLatest)" } else { 'Latest' }))
        if ($verListState[$n] -eq 'loading') {
            [void]$combo.Items.Add('(loading other versions...)')
        } else {
            foreach ($c in $shown) { [void]$combo.Items.Add([string]$c.Version) }
        }
        $combo.SelectedIndex = 0
        $combo.ToolTip = if ($verListState[$n] -eq 'failed') {
            "Only 'Latest' is offered here -- the version list could not be loaded: " + [string]$verListNote[$n]
        } else {
            'Which version this update goes to. Latest is the default; pick another to stop at a specific newer version.'
        }
        $combo.Tag = $null
        $updateTarget[$n] = $null
    }

    $verJobTimer = New-Object System.Windows.Threading.DispatcherTimer
    $verJobTimer.Interval = [TimeSpan]::FromMilliseconds(300)
    $verJobTimer.Add_Tick({
        foreach ($n in @($verJobs.Keys)) {
            $job = $verJobs[$n]
            if (-not $job.Async.IsCompleted) { continue }
            $r = $null
            try {
                $out = @($job.Ps.EndInvoke($job.Async))
                if ($out.Count -gt 0) { $r = $out[$out.Count - 1] }
            } catch { $r = @{ '__status' = 'failed'; '__detail' = $_.Exception.Message; 'Versions' = @() } }
            try { $job.Ps.Dispose() } catch {}
            $verJobs.Remove($n)
            if (-not ($r -is [hashtable])) { $r = @{ '__status' = 'failed'; '__detail' = 'the lookup returned nothing'; 'Versions' = @() } }
            if ($r['__status'] -eq 'ok') {
                $verChoices[$n] = @(Select-UpgradeChoices -Versions $r['Versions'] -InstalledVersion ([string]$installedVer[$n]))
                $verListState[$n] = 'done'
            } else {
                $verChoices[$n] = @()
                $verListState[$n] = 'failed'
                $verListNote[$n] = [string]$r['__detail']
            }
            & $fillVerCombo $n
        }
        if ($verJobs.Count -eq 0) { $verJobTimer.Stop() }
    }.GetNewClosure())

    # Starts the one-time version-list fetch for a row (called when its
    # Update toggle is first lit). Returns at once; the timer above
    # fills the dropdown when winget answers.
    $startVersionList = {
        param($n)
        if ($verListState[$n] -and $verListState[$n] -ne 'none') { return }
        $sApp = $appsAll | Where-Object { $_.Name -eq $n } | Select-Object -First 1
        $sIds = if ($sApp) { @(Get-AppVersionSourceIds $sApp) } else { @() }
        if ($sIds.Count -eq 0) {
            $verListState[$n] = 'done'
        } else {
            try {
                $ps = [powershell]::Create()
                [void]$ps.AddScript($verListScript).AddArgument($sIds)
                $verJobs[$n] = @{ Ps = $ps; Async = $ps.BeginInvoke() }
                $verListState[$n] = 'loading'
                $verJobTimer.Start()
            } catch {
                $verListState[$n] = 'failed'
                $verListNote[$n] = $_.Exception.Message
            }
        }
        & $fillVerCombo $n
    }
    # The wrench-and-gear icon, as WPF Path geometry (same grammar as SVG
    # path data; F1 = nonzero fill so the ring and jaw cutout subpaths,
    # wound the other way, read as holes while the wrench may overlap).
    $wrenchIconData = 'F1 M 21.40,12.00 L 21.16,14.12 L 22.88,15.07 L 21.86,17.52 L 19.98,16.97 L 18.65,18.65 L 16.97,19.98 L 17.52,21.86 L 15.07,22.88 L 14.12,21.16 L 12.00,21.40 L 9.88,21.16 L 8.93,22.88 L 6.48,21.86 L 7.03,19.98 L 5.35,18.65 L 4.02,16.97 L 2.14,17.52 L 1.12,15.07 L 2.84,14.12 L 2.60,12.00 L 2.84,9.88 L 1.12,8.93 L 2.14,6.48 L 4.02,7.03 L 5.35,5.35 L 7.03,4.02 L 6.48,2.14 L 8.93,1.12 L 9.88,2.84 L 12.00,2.60 L 14.12,2.84 L 15.07,1.12 L 17.52,2.14 L 16.97,4.02 L 18.65,5.35 L 19.98,7.03 L 21.86,6.48 L 22.88,8.93 L 21.16,9.88 Z M 18.90,12.00 L 18.82,10.92 L 18.56,9.87 L 18.15,8.87 L 17.58,7.94 L 16.88,7.12 L 16.06,6.42 L 15.13,5.85 L 14.13,5.44 L 13.08,5.18 L 12.00,5.10 L 10.92,5.18 L 9.87,5.44 L 8.87,5.85 L 7.94,6.42 L 7.12,7.12 L 6.42,7.94 L 5.85,8.87 L 5.44,9.87 L 5.18,10.92 L 5.10,12.00 L 5.18,13.08 L 5.44,14.13 L 5.85,15.13 L 6.42,16.06 L 7.12,16.88 L 7.94,17.58 L 8.87,18.15 L 9.87,18.56 L 10.92,18.82 L 12.00,18.90 L 13.08,18.82 L 14.13,18.56 L 15.13,18.15 L 16.06,17.58 L 16.88,16.88 L 17.58,16.06 L 18.15,15.13 L 18.56,14.13 L 18.82,13.08 Z M 14.38,17.07 L 10.78,13.47 L 10.78,13.47 L 10.33,13.57 L 9.88,13.62 L 9.42,13.61 L 8.97,13.55 L 8.53,13.44 L 8.10,13.28 L 7.70,13.07 L 7.32,12.82 L 6.97,12.52 L 6.67,12.18 L 6.40,11.81 L 6.18,11.41 L 6.00,10.99 L 5.88,10.55 L 5.80,10.10 L 5.78,9.65 L 5.82,9.19 L 5.90,8.74 L 6.04,8.31 L 6.23,7.89 L 8.40,10.06 L 8.40,10.06 L 8.50,10.15 L 8.62,10.23 L 8.75,10.30 L 8.88,10.35 L 9.02,10.38 L 9.16,10.40 L 9.30,10.40 L 9.44,10.38 L 9.58,10.35 L 9.71,10.30 L 9.84,10.23 L 9.95,10.15 L 10.06,10.06 L 10.15,9.95 L 10.23,9.84 L 10.30,9.71 L 10.35,9.58 L 10.38,9.44 L 10.40,9.30 L 10.40,9.16 L 10.38,9.02 L 10.35,8.88 L 10.30,8.75 L 10.23,8.62 L 10.15,8.50 L 10.06,8.40 L 7.89,6.23 L 7.89,6.23 L 8.31,6.04 L 8.74,5.90 L 9.19,5.82 L 9.65,5.78 L 10.10,5.80 L 10.55,5.88 L 10.99,6.00 L 11.41,6.18 L 11.81,6.40 L 12.18,6.67 L 12.52,6.97 L 12.82,7.32 L 13.07,7.70 L 13.28,8.10 L 13.44,8.53 L 13.55,8.97 L 13.61,9.42 L 13.62,9.88 L 13.57,10.33 L 13.47,10.78 L 17.07,14.38 L 17.07,14.38 L 17.22,14.55 L 17.35,14.74 L 17.46,14.94 L 17.54,15.16 L 17.60,15.38 L 17.62,15.61 L 17.62,15.84 L 17.60,16.07 L 17.54,16.29 L 17.46,16.50 L 17.35,16.71 L 17.22,16.90 L 17.07,17.07 L 16.90,17.22 L 16.71,17.35 L 16.50,17.46 L 16.29,17.54 L 16.07,17.60 L 15.84,17.62 L 15.61,17.62 L 15.38,17.60 L 15.16,17.54 L 14.94,17.46 L 14.74,17.35 L 14.55,17.22 L 14.38,17.07 Z'

    # Build the category cards once; detection fills them (and refills on
    # every return from a run).
    # Category cards follow the manifest's declared display order;
    # anything not listed there falls to the end alphabetically. Apps
    # inside each card sort by name -- the manifest's own entry order
    # (which follows porting history) never shows to techs.
    $present = @($script:AppManifest | ForEach-Object { $_.Category } | Select-Object -Unique)
    $categories = @()
    foreach ($cat in @($script:CategoryOrder)) {
        if ($cat -in $present) { $categories += $cat }
    }
    foreach ($cat in ($present | Where-Object { $_ -notin $categories } | Sort-Object)) {
        $categories += $cat
    }
    foreach ($cat in $categories) {
        $headerTb = New-Object System.Windows.Controls.TextBlock
        $headerTb.Text = $cat
        $headerTb.FontSize = 14; $headerTb.FontWeight = 'SemiBold'
        $headerTb.Foreground = $tc.CategoryHeader
        $headerTb.Margin = '2,10,0,4'
        [void]$panel.Children.Add($headerTb)

        $card = New-Object System.Windows.Controls.Border
        $card.Background = $tc.CardBg; $card.CornerRadius = $tc.CardRadius
        $card.BorderBrush = $tc.CardBorder; $card.BorderThickness = '1'
        $card.Padding = '12,8'
        $inner = New-Object System.Windows.Controls.StackPanel
        $card.Child = $inner
        [void]$panel.Children.Add($card)

        # Scriptblock sort key on purpose: manifest entries are
        # hashtables, whose keys are NOT properties -- '-Property Name'
        # saw only nulls, and PS 5.1's UNSTABLE sort then scrambled the
        # order arbitrarily (confirmed on screen).
        foreach ($app in ($script:AppManifest | Where-Object { $_.Category -eq $cat } | Sort-Object { $_.Name })) {
            $cb = New-Object System.Windows.Controls.CheckBox
            $cb.Margin = '2,5'
            $cb.FontSize = 13
            $cb.Foreground = $tc.Base
            $sp = New-Object System.Windows.Controls.StackPanel
            $sp.Orientation = 'Horizontal'
            $nameTb = New-Object System.Windows.Controls.TextBlock
            $nameTb.Text = $app.Name
            $stateTb = New-Object System.Windows.Controls.TextBlock
            $stateTb.FontSize = 11.5
            $stateTb.VerticalAlignment = 'Center'
            # Pending-change label: fills in the moment a checkbox
            # disagrees with the machine's current state, so a tech can
            # see at a glance exactly what Proceed is going to do.
            $pendingTb = New-Object System.Windows.Controls.TextBlock
            $pendingTb.FontSize = 11.5
            $pendingTb.FontWeight = 'SemiBold'
            $pendingTb.VerticalAlignment = 'Center'
            [void]$sp.Children.Add($nameTb)
            if (Test-AppNeedsShare $app) {
                $shareTb = New-Object System.Windows.Controls.TextBlock
                $shareTb.Text = '  (uses network share)'
                $shareTb.FontSize = 11
                $shareTb.Foreground = $tc.Faint
                $shareTb.VerticalAlignment = 'Center'
                [void]$sp.Children.Add($shareTb)
            }
            # Latest-version label: sits right after '(installed 1.2.3)'
            # and turns amber when a newer version is published.
            $verTb = New-Object System.Windows.Controls.TextBlock
            $verTb.FontSize = 11.5
            $verTb.VerticalAlignment = 'Center'
            [void]$sp.Children.Add($stateTb); [void]$sp.Children.Add($verTb); [void]$sp.Children.Add($pendingTb)
            $cb.Content = $sp
            if ($app.Notes) { $cb.ToolTip = $app.Notes }
            # Every row is a grid: the checkbox stretches; then, right-
            # aligned, any variant dropdown, the Update toggle, and the
            # wrench at the far right edge.
            $rowGrid = New-Object System.Windows.Controls.Grid
            # Columns: checkbox | variant | update version | Update |
            # wrench | install method. The last three have FIXED widths
            # so the buttons line up down the window whether or not a
            # row shows all of them. The install method is at the far
            # right because it is the control used least.
            # A row with a variant dropdown (the Automate site) lets its
            # Update column shrink to nothing while no Update button is
            # showing, so the dropdown sits beside the wrench and not
            # stranded mid-row; it slides left again if one appears.
            $updColWidth = if ($app.ContainsKey('Variants')) { 'Auto' } else { '82' }
            foreach ($w in @('*', 'Auto', 'Auto', $updColWidth, '44', '34')) {
                $cd = New-Object System.Windows.Controls.ColumnDefinition
                $cd.Width = $w
                [void]$rowGrid.ColumnDefinitions.Add($cd)
            }
            $cb.VerticalAlignment = 'Center'
            [System.Windows.Controls.Grid]::SetColumn($cb, 0)
            [void]$rowGrid.Children.Add($cb)

            # The wrench (Aaron's design): ONE per-row control that
            # replaces the old global 'Interactive installers' toggle.
            # Lit, it means 'show the vendor's own installer window for
            # this app': an interactive install or uninstall when the
            # row has a pending change, and a REPAIR (the vendor's
            # Repair/Modify wizard) when the app is installed and
            # staying. It shows on any row that has an installer to
            # show -- installed now, or checked to be installed.
            $repBtn = New-Object System.Windows.Controls.Primitives.ToggleButton
            $repIcon = New-Object System.Windows.Shapes.Path
            $repIcon.Data = [System.Windows.Media.Geometry]::Parse($wrenchIconData)
            # The icon is drawn in the button's own text color, so it
            # changes with the button (dark on a lit orange toggle).
            $repBind = New-Object System.Windows.Data.Binding 'Foreground'
            $repBind.RelativeSource = New-Object System.Windows.Data.RelativeSource ([System.Windows.Data.RelativeSourceMode]::FindAncestor, [System.Windows.Controls.Primitives.ToggleButton], 1)
            [void]$repIcon.SetBinding([System.Windows.Shapes.Shape]::FillProperty, $repBind)
            $repIcon.Stretch = 'Uniform'
            $repIcon.Width = 16
            $repIcon.Height = 16
            $repBtn.Content = $repIcon
            $repBtn.Style = $win.FindResource('AeroToggle')   # lit = green, same language as the old toggle
            $repBtn.Padding = '6,3'
            $repBtn.Margin = '10,2,2,2'
            $repBtn.VerticalAlignment = 'Center'
            $repBtn.Visibility = 'Collapsed'
            $repBtn.ToolTip = "Use the vendor's own installer window for this app instead of running silently. On an app that is installed and staying installed, this queues a REPAIR -- the vendor's setup opens so you can choose Repair/Modify."
            # The wrench always sits at the FAR RIGHT edge of the row
            # (Aaron's layout call); the Update toggle sits right next
            # to it, and any variant dropdown goes inboard of both.
            $repBtn.HorizontalAlignment = 'Right'
            [System.Windows.Automation.AutomationProperties]::SetName($repBtn, "Show the installer window or repair $($app.Name)")
            [System.Windows.Controls.Grid]::SetColumn($repBtn, 4)
            [void]$rowGrid.Children.Add($repBtn)

            # Update toggle: queues an update of THIS app for Proceed.
            # Shown only where it can do something -- the app is
            # installed, staying installed, and update-managed by this
            # tool (winget-installed, or an explicit Update spec). A
            # word for now; Aaron may swap in an icon later.
            $canUpdate = Test-AppUpdatable $app
            $updBtn = New-Object System.Windows.Controls.Primitives.ToggleButton
            $updBtn.Content = 'Update'
            $updBtn.FontSize = 11.5
            $updBtn.Style = $win.FindResource('AeroToggle')
            $updBtn.Padding = '9,3'
            $updBtn.Margin = '10,2,0,2'
            $updBtn.VerticalAlignment = 'Center'
            $updBtn.Visibility = 'Collapsed'
            $updBtn.ToolTip = "Queues an update of this app to the newest version (or to the version you pick in the dropdown that appears). Light the wrench as well to see the vendor's installer window while it updates."
            $updBtn.HorizontalAlignment = 'Right'
            [System.Windows.Controls.Grid]::SetColumn($updBtn, 3)
            [void]$rowGrid.Children.Add($updBtn)

            # Update-target dropdown: appears beside the Update toggle
            # while it is lit. 'Latest' until the tech picks otherwise.
            $verCombo = New-Object System.Windows.Controls.ComboBox
            $verCombo.MinWidth = 138
            $verCombo.FontSize = 11.5
            $verCombo.Margin = '10,2,0,2'
            $verCombo.VerticalAlignment = 'Center'
            $verCombo.Visibility = 'Collapsed'
            [void]$verCombo.Items.Add('Latest')
            $verCombo.SelectedIndex = 0
            [System.Windows.Automation.AutomationProperties]::SetName($verCombo, "Version to update $($app.Name) to")
            [System.Windows.Controls.Grid]::SetColumn($verCombo, 2)
            [void]$rowGrid.Children.Add($verCombo)
            $verCombos[$app.Name] = $verCombo

            if ($app.ContainsKey('Variants')) {
                # Variant dropdown (e.g. which Automate SITE installer to
                # use). The selection rides the job file to the worker as
                # the step's Variant, for installs and repairs alike.
                $combo = New-Object System.Windows.Controls.ComboBox
                $combo.MinWidth = 150
                $combo.Margin = '10,2,2,2'
                $combo.FontSize = 12
                $combo.ToolTip = ('{0} used when installing {1}.' -f $app.Variants.Label, $app.Name)
                foreach ($choice in (Get-AppVariantChoices $app)) { [void]$combo.Items.Add($choice) }
                $combo.SelectedIndex = 0
                $variantSelections[$app.Name] = [string]$combo.SelectedItem
                $comboName = $app.Name
                $combo.Add_SelectionChanged({
                    $variantSelections[$comboName] = [string]$combo.SelectedItem
                    & $restartIdle
                }.GetNewClosure())
                [System.Windows.Automation.AutomationProperties]::SetName($combo, ('{0} for {1}' -f $app.Variants.Label, $app.Name))
                [System.Windows.Controls.Grid]::SetColumn($combo, 1)
                [void]$rowGrid.Children.Add($combo)
                $variantCombos[$app.Name] = $combo
            }
            # Install-method button, on EVERY row at the far right: just
            # a small down arrow. Clicking it drops a menu (the method in
            # use, the default, then any others). It is lit while an
            # alternate method is chosen. With no alternates it is greyed
            # out and disabled, and its tooltip names the method.
            $mNamesRow = @(Get-AppMethodNames $app)
            $mBtn = New-Object System.Windows.Controls.Primitives.ToggleButton
            $mArrow = New-Object System.Windows.Shapes.Path
            # Lucide 'chevron-down' (24x24 grid, stroke 2, round caps).
            $mArrow.Data = [System.Windows.Media.Geometry]::Parse('M6,9 L12,15 L18,9')
            $mBind = New-Object System.Windows.Data.Binding 'Foreground'
            $mBind.RelativeSource = New-Object System.Windows.Data.RelativeSource ([System.Windows.Data.RelativeSourceMode]::FindAncestor, [System.Windows.Controls.Primitives.ToggleButton], 1)
            [void]$mArrow.SetBinding([System.Windows.Shapes.Shape]::StrokeProperty, $mBind)
            $mArrow.StrokeThickness = 2
            $mArrow.StrokeStartLineCap = 'Round'; $mArrow.StrokeEndLineCap = 'Round'; $mArrow.StrokeLineJoin = 'Round'
            $mArrow.Width = 12
            $mArrow.Height = 7
            $mArrow.Stretch = 'Uniform'
            $mBtn.Content = $mArrow
            $mBtn.Style = $win.FindResource('AeroToggle')
            $mBtn.Padding = '5,6'
            $mBtn.Margin = '6,2,2,2'
            $mBtn.VerticalAlignment = 'Center'
            $mBtn.HorizontalAlignment = 'Right'
            [System.Windows.Controls.ToolTipService]::SetShowOnDisabled($mBtn, $true)
            if ($mNamesRow.Count -gt 1) {
                $mBtn.ToolTip = "Install method: $($mNamesRow[0]) (default). Click to change."
                # A method chosen before a style change is still in force.
                $mAltNow = Get-AppMethodChoice -Name $app.Name
                if ($mAltNow) {
                    $mBtn.IsChecked = $true
                    $mBtn.ToolTip = "Install method: $mAltNow (the default is $($mNamesRow[0])). Click to change."
                }
                $mBtnName = $app.Name
                $mBtn.Add_Click({ & $showMethodMenu $mBtnName }.GetNewClosure())
            } else {
                $mBtn.IsEnabled = $false
                $mBtn.Opacity = 0.4
                $mBtn.ToolTip = "Install method: $($mNamesRow[0]). This is its only install method."
            }
            [System.Windows.Automation.AutomationProperties]::SetName($mBtn, "Install method for $($app.Name)")
            [System.Windows.Controls.Grid]::SetColumn($mBtn, 5)
            [void]$rowGrid.Children.Add($mBtn)
            $methodButtons[$app.Name] = $mBtn
            [void]$inner.Children.Add($rowGrid)
            $checkboxes[$app.Name]    = $cb
            $stateLabels[$app.Name]   = $stateTb
            $pendingLabels[$app.Name] = $pendingTb
            $wrenchButtons[$app.Name] = $repBtn
            $updateButtons[$app.Name] = $updBtn
            $verLabels[$app.Name]     = $verTb

            # Locals for the closure (GetNewClosure captures per-iteration
            # copies -- exactly what a loop needs; and no $script: refs,
            # per this file's closure-scoping rule).
            $appName = $app.Name
            $pendingHandler = {
                & $restartIdle   # activity resets the idle countdown
                $have = [bool]$baseline[$appName]
                $want = [bool]$cb.IsChecked
                # The wrench shows wherever there is an installer to
                # show: the app is installed now, or checked to become
                # installed. A row that is absent and staying absent has
                # nothing to run, so the wrench hides and clears.
                if ($have -or $want) {
                    $repBtn.Visibility = 'Visible'
                } else {
                    $repBtn.Visibility = 'Collapsed'
                    $wrenchQueue[$appName] = $false
                    if ($repBtn.IsChecked) { $repBtn.IsChecked = $false }   # re-fires this handler once, harmlessly
                }
                # The Update toggle only makes sense for an app that is
                # installed and STAYING installed; unchecking the box
                # (an uninstall) hides and clears it.
                if ($canUpdate -and $have -and $want) {
                    $updBtn.Visibility = 'Visible'
                } else {
                    $updBtn.Visibility = 'Collapsed'
                    $updateQueue[$appName] = $false
                    if ($updBtn.IsChecked) { $updBtn.IsChecked = $false }   # re-fires this handler once, harmlessly
                }
                $wrench = [bool]$wrenchQueue[$appName]
                $upd = [bool]$updateQueue[$appName]
                $verCombo.Visibility = if ($upd -and $canUpdate -and $have -and $want) { 'Visible' } else { 'Collapsed' }
                # While the dropdown is showing it already names the
                # version, so the 'x available' label steps aside -- with
                # both on the row the pending text was cut off (seen on
                # screen: '(will be UPDATE').
                $verTb.Visibility = if ($verCombo.Visibility -eq 'Visible') { 'Collapsed' } else { 'Visible' }
                if ($want -and -not $have) {
                    $pendingTb.Text = if ($wrench) { '  (will be INSTALLED - vendor window shown)' } else { '  (will be INSTALLED)' }
                    $pendingTb.Foreground = $tc.PendInstall
                } elseif (-not $want -and $have) {
                    $pendingTb.Text = if ($wrench) { '  (will be UNINSTALLED - vendor window shown)' } else { '  (will be UNINSTALLED)' }
                    $pendingTb.Foreground = $tc.PendUninstall
                } elseif ($want -and $have -and $upd) {
                    # Update + wrench = an update with the vendor window
                    # shown; the wrench alone (below) is a repair.
                    $tgt = $updateTarget[$appName]
                    $toTxt = if ($tgt) { ' to ' + [string]$tgt.Version } else { '' }
                    $pendingTb.Text = if ($wrench) { "  (will be UPDATED$toTxt - vendor window shown)" } else { "  (will be UPDATED$toTxt)" }
                    $pendingTb.Foreground = $tc.PendUpdate
                } elseif ($want -and $have -and $wrench) {
                    $pendingTb.Text = '  (will be REPAIRED - vendor window shown)'
                    $pendingTb.Foreground = $tc.Amber
                } else {
                    $pendingTb.Text = ''
                }
            }.GetNewClosure()
            $cb.Add_Checked($pendingHandler)
            $cb.Add_Unchecked($pendingHandler)
            $repBtn.Add_Checked({
                $wrenchQueue[$appName] = $true
                & $pendingHandler
            }.GetNewClosure())
            $repBtn.Add_Unchecked({
                $wrenchQueue[$appName] = $false
                & $pendingHandler
            }.GetNewClosure())
            $updBtn.Add_Checked({
                $updateQueue[$appName] = $true
                & $startVersionList $appName   # first time: fetch the list in the background
                & $pendingHandler
            }.GetNewClosure())
            $updBtn.Add_Unchecked({
                $updateQueue[$appName] = $false
                # Un-queueing forgets the chosen target: back to Latest.
                $updateTarget[$appName] = $null
                if ($verCombo.SelectedIndex -ne 0) {
                    $verCombo.Tag = 'filling'; $verCombo.SelectedIndex = 0; $verCombo.Tag = $null
                }
                & $pendingHandler
            }.GetNewClosure())
            $verCombo.Add_SelectionChanged({
                if ($verCombo.Tag -eq 'filling') { return }
                $idx = $verCombo.SelectedIndex
                $list = @($verShown[$appName] | Where-Object { $_ })
                if ($idx -ge 1 -and $verListState[$appName] -ne 'loading' -and ($idx - 1) -lt $list.Count) {
                    $updateTarget[$appName] = $list[$idx - 1]
                } else {
                    # 'Latest', or the 'loading...' placeholder (which
                    # is not a choice -- snap back to Latest).
                    $updateTarget[$appName] = $null
                    if ($idx -gt 0) { $verCombo.Tag = 'filling'; $verCombo.SelectedIndex = 0; $verCombo.Tag = $null }
                }
                & $pendingHandler
            }.GetNewClosure())
        }
    }

    # Fills every row's version text from what is known right now:
    # '(installed 24.08)' plus, once the latest-version lookup has
    # answered, 'latest 25.01' -- amber and flagged when it is newer than
    # what is installed. Plain scriptblock: called after each scan and
    # again when the background lookup completes.
    $refreshVersions = {
        foreach ($app in $appsAll) {
            $name = $app.Name
            $have = [bool]$baseline[$name]
            $iv = [string]$installedVer[$name]
            $lbl = $stateLabels[$name]
            if ($have) {
                $lbl.Text = if ($iv) { "  (installed $iv)" } else { '  (installed)' }
                $lbl.Foreground = $tc.Installed
            } else {
                $lbl.Text = '  (not installed)'
                $lbl.Foreground = $tc.NotInstalled
            }
            $vt = $verLabels[$name]
            $ub = $updateButtons[$name]
            $lid = Get-AppLatestId $app
            $lv = if ($lid) { [string]$latestVer[$lid] } else { '' }
            $newer = $false
            if (-not $lv) {
                $vt.Text = ''
            } elseif ($have -and $iv) {
                $cmp = Compare-VersionLoose $iv $lv
                if ($null -ne $cmp -and $cmp -lt 0) {
                    $newer = $true
                    $vt.Text = "  $arrow $lv available"
                    $vt.Foreground = $tc.Amber
                    $vt.FontWeight = 'SemiBold'
                } elseif ($null -ne $cmp) {
                    $vt.Text = '  (up to date)'
                    $vt.Foreground = $tc.Faint
                    $vt.FontWeight = 'Normal'
                } else {
                    $vt.Text = "  (latest $lv)"
                    $vt.Foreground = $tc.Faint
                    $vt.FontWeight = 'Normal'
                }
            } else {
                $vt.Text = "  (latest $lv)"
                $vt.Foreground = $tc.Faint
                $vt.FontWeight = 'Normal'
            }
            # A newer version makes the row's Update toggle stand out.
            $ub.FontWeight = if ($newer) { 'Bold' } else { 'Normal' }
        }
    }

    # Latest-version lookup, off the UI thread: the window never waits on
    # the network. A background runspace runs the manifest's
    # self-contained Get-WingetLatestVersions; a timer polls for its
    # result and then refreshes the labels. (Timer ticks doing light UI
    # work are fine -- the rule is no dispatcher PUMPING in handlers.)
    $latestScript = "param([string[]]`$Ids)`nfunction Get-WingetLatestVersions {`n" + ${function:Get-WingetLatestVersions}.ToString() + "`n}`nGet-WingetLatestVersions -Ids `$Ids"
    $latestTimer = New-Object System.Windows.Threading.DispatcherTimer
    $latestTimer.Interval = [TimeSpan]::FromMilliseconds(300)
    $latestTimer.Add_Tick({
        if (-not $latestState.Async -or -not $latestState.Async.IsCompleted) { return }
        $latestTimer.Stop()
        $r = $null
        try {
            $out = @($latestState.Ps.EndInvoke($latestState.Async))
            # No manual unwrapping: PowerShell sees through the PSObject
            # wrapper on its own, and asking a wrapped hashtable for
            # '.BaseObject' is read as a KEY lookup that returns $null
            # (caught in testing -- it silently emptied the result).
            if ($out.Count -gt 0) { $r = $out[$out.Count - 1] }
        } catch { $r = @{ '__status' = 'failed'; '__detail' = $_.Exception.Message } }
        try { $latestState.Ps.Dispose() } catch {}
        $latestState.Ps = $null
        $latestState.Async = $null
        if (-not ($r -is [hashtable])) { $r = @{ '__status' = 'failed'; '__detail' = 'the lookup returned nothing' } }
        if ($r['__status'] -ne 'failed') {
            $latestVer.Clear()
            foreach ($k in @($r.Keys)) { if ($k -notlike '__*') { $latestVer[$k] = $r[$k] } }
        }
        switch ($r['__status']) {
            'ok'    { $verText.Text = 'Latest versions checked ' + (Get-Date).ToString('h:mm tt'); $verText.ToolTip = "Newest published versions, read from winget's source index." }
            'stale' { $verText.Text = 'Latest versions: cached copy (refresh failed)'; $verText.ToolTip = [string]$r['__detail'] }
            default { $verText.Text = 'Latest versions unavailable (hover for why)'; $verText.ToolTip = [string]$r['__detail'] }
        }
        & $refreshVersions
        # Rows already queued for update, still on 'Latest': show the
        # version number that 'Latest' now resolves to.
        foreach ($qn in @($updateQueue.Keys)) {
            if ($updateQueue[$qn] -and -not $updateTarget[$qn]) { & $fillVerCombo $qn }
        }
    }.GetNewClosure())
    $startLatestLookup = {
        if ($latestState.Ps) { return }   # one lookup at a time
        # Ids are worked out fresh each time: an app's id can depend on
        # what is installed (Node.js follows its installed major line).
        $idsNow = @($appsAll | ForEach-Object { Get-AppLatestId $_ } | Where-Object { $_ } | Select-Object -Unique)
        if ($idsNow.Count -eq 0) { return }
        try {
            $ps = [powershell]::Create()
            [void]$ps.AddScript($latestScript).AddArgument($idsNow)
            $latestState.Ps = $ps
            $latestState.Async = $ps.BeginInvoke()
            $verText.Text = 'Checking latest versions...'
            $verText.ToolTip = $null
            $latestTimer.Start()
        } catch {
            $latestState.Ps = $null; $latestState.Async = $null
            $verText.Text = 'Latest versions unavailable (hover for why)'
            $verText.ToolTip = $_.Exception.Message
        }
    }

    $refreshVariants = {
        # Re-discover variant choices and merge NEW names into each
        # dropdown without disturbing the current selection. Called when
        # the share may have just become reachable: right after the
        # credential gate connects, on Rescan, and on returns to the menu.
        foreach ($name in @($variantCombos.Keys)) {
            $combo = $variantCombos[$name]
            $app = $appsAll | Where-Object { $_.Name -eq $name } | Select-Object -First 1
            if (-not $app) { continue }
            foreach ($choice in (Get-AppVariantChoices $app)) {
                if (-not $combo.Items.Contains($choice)) { [void]$combo.Items.Add($choice) }
            }
        }
    }

    $rescan = {
        # $carry (only on a style change) = the previous window's scan
        # results, used as-is so nothing is detected again.
        param($carry)
        # A rescan reflects the machine's real state, so any profile
        # pre-selection is stale -- reset the selector (its handler then
        # re-baselines the boxes, which the scan below re-fills anyway).
        if ($profileCombo.SelectedIndex -ne 0) { $profileCombo.SelectedIndex = 0 }
        # One fresh read of Add/Remove Programs for every app's
        # installed-version lookup in this scan.
        if (-not $carry) { try { Start-ScanCache } catch {} }
        foreach ($app in $script:AppManifest) {
            $installed = $false
            if ($carry) {
                $installed = [bool]$carry.Baseline[$app.Name]
                $installedVer[$app.Name] = $carry.InstalledVer[$app.Name]
            } else {
                try { $installed = [bool](& $app.Detect) } catch {}
                $installedVer[$app.Name] = if ($installed) { Get-AppInstalledVersion -App $app } else { $null }
            }
            $baseline[$app.Name] = $installed
            $checkboxes[$app.Name].IsChecked = $installed
            # Queued updates clear with the scan, like lit wrenches; the
            # Update toggle shows on installed, update-managed rows.
            $updateQueue[$app.Name] = $false
            $updateTarget[$app.Name] = $null
            $verListState[$app.Name] = 'none'   # refetched the next time Update is lit
            $verChoices[$app.Name] = @()
            $verCombos[$app.Name].Visibility = 'Collapsed'
            $ub = $updateButtons[$app.Name]
            if ($ub.IsChecked) { $ub.IsChecked = $false }
            $ub.Visibility = if ($installed -and (Test-AppUpdatable $app)) { 'Visible' } else { 'Collapsed' }
            # A rescan clears every lit wrench (the world just changed
            # under them). The wrench shows wherever something could run
            # interactively; after a rescan box state = installed state,
            # so that is simply the installed rows.
            $wrenchQueue[$app.Name] = $false
            $rb = $wrenchButtons[$app.Name]
            if ($rb.IsChecked) { $rb.IsChecked = $false }
            $rb.Visibility = if ($installed) { 'Visible' } else { 'Collapsed' }
            # Clear the pending label explicitly: setting IsChecked to a
            # value it already has fires no event, so a stale pending tag
            # from before the run could otherwise survive a rescan.
            $pendingLabels[$app.Name].Text = ''
        }
        # '(installed 1.2.3)' and the latest-version labels, from what is
        # known now (the background lookup refreshes them again later).
        & $refreshVersions
    }
    & $rescan $carryIn
    if ($carryIn) {
        # Put back what the tech had set in the previous window: the
        # newest-version numbers, site choices, ticked boxes, and lit
        # Update and wrench buttons. (A specific update version picked
        # in a dropdown goes back to Latest.)
        foreach ($k in @($carryIn.LatestVer.Keys)) { $latestVer[$k] = $carryIn.LatestVer[$k] }
        foreach ($n in @($carryIn.Variants.Keys)) {
            $vc = $variantCombos[$n]
            if ($vc -and $vc.Items.Contains($carryIn.Variants[$n])) { $vc.SelectedItem = $carryIn.Variants[$n] }
        }
        foreach ($n in @($checkboxes.Keys)) {
            if ($carryIn.Checked.ContainsKey($n)) { $checkboxes[$n].IsChecked = [bool]$carryIn.Checked[$n] }
        }
        foreach ($n in @($checkboxes.Keys)) {
            if ($carryIn.Update[$n] -and $updateButtons[$n].Visibility -eq 'Visible') { $updateButtons[$n].IsChecked = $true }
            if ($carryIn.Wrench[$n] -and $wrenchButtons[$n].Visibility -eq 'Visible') { $wrenchButtons[$n].IsChecked = $true }
        }
        & $refreshVersions
        try { $win.FindName('ListScroll').ScrollToVerticalOffset([double]$carryIn.Scroll) } catch {}
    }
    & $restartIdle
    & $startLatestLookup

    # Rescan with visible feedback, timer-phased: the click handler only
    # dims the list and swaps the button text, then RETURNS so WPF paints
    # that state naturally; the timer's first tick does the actual scan
    # and its second restores the visuals. (The first version forced a
    # render pump inside the handler, which crashed the whole app --
    # CONFIRMED. No dispatcher pumping in handlers, ever.)
    $profileCombo.Add_SelectionChanged({
        & $restartIdle
        # Reset to the machine's REAL state first, then layer the
        # profile's pre-selections on top; '(no profile)' is just the
        # reset. Nothing is ever unchecked below the machine state.
        foreach ($name in @($checkboxes.Keys)) {
            $checkboxes[$name].IsChecked = [bool]$baseline[$name]
        }
        $sel = [string]$profileCombo.SelectedItem
        if ($sel -and $sel -ne '(no profile)') {
            $prof = $profilesAll | Where-Object { $_.Name -eq $sel } | Select-Object -First 1
            if ($prof) {
                $unknown = @()
                foreach ($n in @($prof.Apps)) {
                    if ($checkboxes.ContainsKey($n)) {
                        $checkboxes[$n].IsChecked = $true
                    } else {
                        $unknown += $n
                    }
                }
                if ($unknown.Count -gt 0) {
                    [void](Show-AeroDialog -Title 'Profile name mismatch' -Buttons OK -Owner $win -Message ("The '$sel' profile lists app names that are not in the manifest (fix the profile or the app Name): " + ($unknown -join ', ')))
                }
            }
        }
    }.GetNewClosure())

    $btnRescan = $win.FindName('BtnRescan')
    $rsTimer = New-Object System.Windows.Threading.DispatcherTimer
    $rsTimer.Interval = [TimeSpan]::FromMilliseconds(80)
    $rsTimer.Add_Tick({
        if ($rsTimer.Tag -eq 0) {
            $rsTimer.Tag = 1
            try {
                & $rescan
                & $refreshVariants
                & $restartIdle
                & $startLatestLookup   # cheap: the index is cached for hours
            } catch {
                [void][System.Windows.MessageBox]::Show("Rescan failed: $($_.Exception.Message)", 'RWW Apps Deploy', 'OK', 'Warning')
            }
            $rsTimer.Interval = [TimeSpan]::FromMilliseconds(400)
            return
        }
        $rsTimer.Stop()
        $rsTimer.Interval = [TimeSpan]::FromMilliseconds(80)
        $panel.Opacity = 1.0
        $btnRescan.Content = 'Rescan'
        $btnRescan.IsEnabled = $true
    }.GetNewClosure())
    $btnRescan.Add_Click({
        if (-not $btnRescan.IsEnabled) { return }
        $btnRescan.IsEnabled = $false
        $btnRescan.Content = 'Rescanning...'
        $panel.Opacity = 0.45
        $rsTimer.Tag = 0
        $rsTimer.Start()
    }.GetNewClosure())

    $win.FindName('BtnQuit').Add_Click({ $win.Close() }.GetNewClosure())

    # Copied into a LOCAL on purpose: inside a GetNewClosure'd handler,
    # $script: refers to the closure's own dynamic-module scope, NOT this
    # script's -- $script:AppManifest resolves to $null there, so the
    # diff loop below would iterate zero times and every Proceed click
    # would report "Nothing to do" (confirmed on a real machine).
    # GetNewClosure captures LOCALS reliably, so a local copy is the fix.
    $apps = @($script:AppManifest)

    $win.FindName('BtnProceed').Add_Click({
        $installs = @(); $uninstalls = @(); $updates = @(); $repairs = @(); $unchanged = 0
        foreach ($app in $apps) {
            $want = [bool]$checkboxes[$app.Name].IsChecked
            $have = [bool]$baseline[$app.Name]
            if ($want -and -not $have)      { $installs   += $app.Name }
            elseif (-not $want -and $have)  { $uninstalls += $app.Name }
            # Update wins over repair: Update + wrench means 'update,
            # with the vendor window shown'; the wrench alone is a repair.
            elseif ($want -and $have -and $updateQueue[$app.Name]) { $updates += $app.Name }
            elseif ($want -and $have -and $wrenchQueue[$app.Name]) { $repairs += $app.Name }
            else                            { $unchanged++ }
        }
        if ($installs.Count -eq 0 -and $uninstalls.Count -eq 0 -and $updates.Count -eq 0 -and $repairs.Count -eq 0) {
            [void](Show-AeroDialog -Title 'Nothing to do' -Buttons OK -Owner $win -Message "Every checkbox already matches this machine's current state and nothing is queued. Change a checkbox, click an installed row's Update button, or click its wrench to repair it with the vendor's own installer.")
            return
        }

        # SYSTEM/Backstage guard: uninstalling under other active users.
        if ($uninstalls.Count -gt 0 -and (Test-IsSystem)) {
            $others = Get-ActiveUserSessions
            if ($others.Count -gt 0) {
                $okUsers = Show-AeroDialog -Title 'Users are logged on' -Owner $win -Message ("You are running as SYSTEM (Backstage) and these users are actively logged on:`n`n  " + ($others -join ', ') + "`n`nThe plan removes: " + ($uninstalls -join ', ') + ". Removing apps someone may be using right now can close their work. Continue anyway?")
                if (-not $okUsers) { return }
            }
        }

        $planNames = @($installs + $uninstalls + $repairs)
        $shareNames = @()
        $odtCached = Test-Path -LiteralPath (Join-Path $env:ProgramData 'RWW\AppsDeploy\Stage\odt-setup.exe')
        foreach ($app in $apps) {
            if ($app.Name -notin $planNames) { continue }
            # A repair runs the app's INSTALL method again, so it shares
            # the install spec's share needs (an Office repair pulls the
            # ODT from the share like an install does).
            $action = if ($app.Name -in $uninstalls) { 'Uninstall' } else { 'Install' }
            $spec = $app[$action]
            if (-not ($spec -is [hashtable] -and ($spec.Engine -eq 'Odt' -or $spec.NeedsShare))) { continue }
            # ODT uninstalls run from the locally cached setup.exe when
            # one exists -- no share, no credential prompt.
            if ($action -eq 'Uninstall' -and $spec.Engine -eq 'Odt' -and $odtCached) { continue }
            # Generic form of the same idea: a spec can name the local
            # file that makes the share unnecessary (e.g. the Automate
            # agent's cached generic uninstaller).
            if ($spec.SkipShareIfPresent -and (Test-Path -LiteralPath $spec.SkipShareIfPresent -ErrorAction SilentlyContinue)) { continue }
            $shareNames += $app.Name
        }

        # Default-variant guard (Aaron's ask): an install still carrying a
        # flagged variant's DEFAULT choice (the Automate agent on 'New
        # PCs') gets an explicit confirm; No backs out untouched so the
        # tech can pick the right one.
        foreach ($app in $apps) {
            if (($app.Name -in $installs -or $app.Name -in $repairs) -and $app.ContainsKey('Variants') -and $app.Variants.WarnOnDefault) {
                $sel = [string]$variantSelections[$app.Name]
                if ($sel -eq [string]$app.Variants.Default) {
                    $actWord = if ($app.Name -in $repairs) { 'repair (reinstall)' } else { 'install' }
                    $q = "$($app.Name) is about to $actWord with the DEFAULT $($app.Variants.Label): '$sel'.`n`nIs that the right $($app.Variants.Label) for this machine? (No returns to the menu so you can pick a different one.)"
                    if (-not (Show-AeroDialog -Title ('Default {0} selected' -f $app.Variants.Label) -Owner $win -Message $q)) { return }
                }
            }
        }

        $installsDisplay = @(foreach ($n in $installs) {
            $d = if ($variantSelections.ContainsKey($n)) { '{0} ({1})' -f $n, $variantSelections[$n] } else { $n }
            if ($wrenchQueue[$n]) { $d + ' [vendor window]' } else { $d }
        })
        $uninstallsDisplay = @(foreach ($n in $uninstalls) {
            if ($wrenchQueue[$n]) { $n + ' [vendor window]' } else { $n }
        })
        $repairsDisplay = @(foreach ($n in $repairs) {
            if ($variantSelections.ContainsKey($n)) { '{0} ({1})' -f $n, $variantSelections[$n] } else { $n }
        })
        # Updates show 'installed -> latest' when both are known, so
        # the confirm says exactly what is about to change.
        $updatesDisplay = @(foreach ($n in $updates) {
            $d = $n
            $uApp = $apps | Where-Object { $_.Name -eq $n } | Select-Object -First 1
            $uId = if ($uApp) { Get-AppLatestId $uApp } else { $null }
            $uLatest = if ($uId) { [string]$latestVer[$uId] } else { '' }
            # A version picked from the row's dropdown overrides Latest.
            if ($updateTarget[$n]) { $uLatest = [string]$updateTarget[$n].Version }
            $uHave = [string]$installedVer[$n]
            if ($uHave -and $uLatest) { $d = '{0} ({1} {2} {3})' -f $n, $uHave, $arrow, $uLatest }
            elseif ($uHave) { $d = '{0} ({1})' -f $n, $uHave }
            if ($wrenchQueue[$n]) { $d + ' [vendor window]' } else { $d }
        })
        $msg = "The following changes will be made:`n"
        if ($installs.Count   -gt 0) { $msg += "`nINSTALL:   " + ($installsDisplay -join ', ') }
        if ($uninstalls.Count -gt 0) { $msg += "`nUNINSTALL: " + ($uninstallsDisplay -join ', ') }
        if ($updates.Count    -gt 0) { $msg += "`nUPDATE:    " + ($updatesDisplay -join ', ') }
        if ($repairs.Count    -gt 0) { $msg += "`nREPAIR:    " + ($repairsDisplay -join ', ') + ' (vendor window)' }
        $msg += "`n`nUnchanged: $unchanged app(s)."
        if ($shareNames.Count -gt 0) { $msg += "`n`nUses the installer share (may ask for credentials): " + ($shareNames -join ', ') }
        $msg += "`n`nProceed?"
        if (-not (Show-AeroDialog -Title 'Confirm changes' -Owner $win -Message $msg)) { return }

        # Share gate: just-in-time, only for plans that touch the share,
        # and silent when access already exists (domain-joined tech).
        if ($shareNames.Count -gt 0 -and -not (Ensure-ShareAccess -Owner $win)) { return }
        # The share is reachable now -- fill in any dropdown choices the
        # menu could not discover before credentials existed.
        if ($shareNames.Count -gt 0) { & $refreshVariants }

        # Interactivity rides per step now (the row's wrench), not as a
        # global job flag: a lit wrench on a pending change makes THAT
        # install/uninstall show its vendor window; a repair exists only
        # via the wrench, so repairs are always interactive here.
        $steps = @()
        foreach ($n in $uninstalls) {
            $step = @{ Name = $n; Action = 'Uninstall' }
            if ($wrenchQueue[$n]) { $step.Interactive = $true }
            $steps += $step
        }
        foreach ($n in $installs) {
            $step = @{ Name = $n; Action = 'Install' }
            if ($variantSelections.ContainsKey($n)) { $step.Variant = $variantSelections[$n] }
            if ($wrenchQueue[$n]) { $step.Interactive = $true }
            $steps += $step
        }
        foreach ($n in $updates) {
            $step = @{ Name = $n; Action = 'Update' }
            if ($wrenchQueue[$n]) { $step.Interactive = $true }
            # No target = newest version. A chosen one rides along with
            # the package id it is published under.
            if ($updateTarget[$n]) {
                $step.Version = [string]$updateTarget[$n].Version
                $step.VersionId = [string]$updateTarget[$n].Id
                $step.Expect = [string]$updateTarget[$n].Version
            } else {
                # What the row showed as available: the worker fails the
                # step if the app is still below this afterwards.
                $eApp = $apps | Where-Object { $_.Name -eq $n } | Select-Object -First 1
                $eId = if ($eApp) { Get-AppLatestId $eApp } else { $null }
                if ($eId -and $latestVer[$eId]) { $step.Expect = [string]$latestVer[$eId] }
            }
            $steps += $step
        }
        foreach ($n in $repairs) {
            $step = @{ Name = $n; Action = 'Repair'; Interactive = $true }
            if ($variantSelections.ContainsKey($n)) { $step.Variant = $variantSelections[$n] }
            $steps += $step
        }

        $idleTimer.Stop()
        $idleText.Text = ''
        $outcome = Show-ProgressWindow -Plan $steps -OwnerWindow $win
        if ($outcome -eq 'repeat') {
            & $rescan   # the world changed; reflect it before the next pass
            & $refreshVariants
            & $restartIdle
        } else {
            $win.Close()
        }
    }.GetNewClosure())

    Wait-WindowClosed -Window $win -Hold $uiFlags
    # This window is finished: stop its timers so nothing ticks against
    # it if the menu is about to be redrawn in another style.
    foreach ($tm in @($idleTimer, $verJobTimer, $latestTimer, $rsTimer)) { try { $tm.Stop() } catch {} }
    # Safety net: the window this one replaced should already be closed.
    if ($carryIn -and $carryIn.OldWindow) { try { $carryIn.OldWindow.Close() } catch {} }
    if ($uiFlags.Restyle) {
        Set-UiTheme -Name $uiFlags.Restyle -Save
        # Hand the next window everything this one knew.
        $carryOut = @{
            Baseline = $baseline; InstalledVer = $installedVer; LatestVer = $latestVer
            Checked = @{}; Update = @{}; Wrench = @{}; Variants = @{}
            Left = $uiFlags.Left; Top = $uiFlags.Top; Width = $uiFlags.Width; Height = $uiFlags.Height
            Maximized = [bool]$uiFlags.Maximized; Scroll = $uiFlags.Scroll
            OldWindow = $win
        }
        foreach ($n in @($checkboxes.Keys)) {
            $carryOut.Checked[$n] = [bool]$checkboxes[$n].IsChecked
            $carryOut.Update[$n]  = [bool]$updateQueue[$n]
            $carryOut.Wrench[$n]  = [bool]$wrenchQueue[$n]
        }
        foreach ($n in @($variantSelections.Keys)) { $carryOut.Variants[$n] = $variantSelections[$n] }
        $script:MenuCarry = $carryOut
        $script:ReopenMenu = $true
    }
}

# =============================== Main ===============================
if (-not (Test-IsElevated)) {
    [void][System.Windows.MessageBox]::Show('Apps Deploy must run elevated. Launch it from AppsDeploy.bat (or an elevated prompt).', 'RWW Apps Deploy', 'OK', 'Warning')
    exit 3
}
if (-not (Test-Path $script:WorkerPath)) {
    [void][System.Windows.MessageBox]::Show("AppsDeploy-Worker.ps1 was not found next to this script:`n$script:WorkerPath", 'RWW Apps Deploy', 'OK', 'Error')
    exit 2
}

# DETACH from this process's own console window (it only exists because
# powershell -File needs a host; the WPF windows are the real interface).
# Detaching -- not minimizing -- matters on Windows 11, where Windows
# Terminal is the default console host: with a minimized console, this
# process LIVED INSIDE a Terminal window, so uninstalling Windows
# Terminal through this very tool killed the whole app mid-run, and
# reinstalling it surfaced a stray Terminal window (CONFIRMED on
# WSTEST001). After FreeConsole there is no console for any host to own.
# Done after the checks above so an elevation/missing-file error still
# shows a normal console.
# ------------------- Console mode (Backstage fallback) -------------------
# WPF cannot composite on hidden desktops: in ConnectWise Backstage the
# whole window renders BLACK (confirmed; software rendering and the
# no-display-device switch do not help -- WPF's presentation REQUIRES
# DWM composition, which such desktops lack). The two-process design
# makes the fallback cheap: same manifest, same worker, same job file
# and log -- only the face is a text menu.

function Get-CurrentDesktopName {
    try {
        Add-Type -Name DesktopUtil -Namespace RWW -MemberDefinition @'
[DllImport("user32.dll")] public static extern IntPtr GetThreadDesktop(uint dwThreadId);
[DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
[DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern bool GetUserObjectInformationW(IntPtr hObj, int nIndex, System.Text.StringBuilder pvInfo, uint nLength, out uint lpnLengthNeeded);
'@ -ErrorAction Stop
    } catch {}
    try {
        $sb = New-Object System.Text.StringBuilder 256
        $needed = [uint32]0
        $h = [RWW.DesktopUtil]::GetThreadDesktop([RWW.DesktopUtil]::GetCurrentThreadId())
        if ([RWW.DesktopUtil]::GetUserObjectInformationW($h, 2, $sb, 256, [ref]$needed)) { return $sb.ToString() }
    } catch {}
    return 'Default'
}

function Write-Con {
    param([string]$Text, [ConsoleColor]$Color = [ConsoleColor]::Gray)
    Write-Host $Text -ForegroundColor $Color
}

function Ensure-ShareAccessConsole {
    # Console twin of Ensure-ShareAccess: same probe, Read-Host prompts.
    $srv = $null
    foreach ($h in $script:ShareServerHosts) {
        try {
            $t = New-Object System.Net.Sockets.TcpClient
            $iar = $t.BeginConnect($h, 445, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne(2000) -and $t.Connected) { $t.Close(); $srv = $h; break }
            $t.Close()
        } catch {}
    }
    if (-not $srv) {
        Write-Con "The installer share server is not reachable at all (TCP 445) -- share-based steps cannot run right now." Red
        return $false
    }
    $unc = "\\$srv\systems$"
    if (Test-Path "$unc\Software" -ErrorAction SilentlyContinue) { return $true }
    while ($true) {
        Write-Con "This plan needs the installer share ($unc) and this session has no access to it." Yellow
        $user = Read-Host "  Username (RPSINC\username; blank cancels)"
        if ([string]::IsNullOrWhiteSpace($user)) { return $false }
        $sec = Read-Host "  Password" -AsSecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { $plain = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
        $rc = Invoke-HiddenExe -FilePath 'net.exe' -Arguments ('use "{0}" "{1}" /user:{2} /persistent:no' -f $unc, $plain, $user)
        $plain = $null
        if ($rc -eq 0 -and (Test-Path "$unc\Software" -ErrorAction SilentlyContinue)) {
            $script:ShareMappedTo += $unc
            return $true
        }
        [void](Invoke-HiddenExe -FilePath 'net.exe' -Arguments ('use "{0}" /delete /y' -f $unc))
        Write-Con "  Could not connect with those credentials. Try again or leave the username blank to cancel." Red
    }
}

function Invoke-ConsoleRun {
    # Console twin of Show-ProgressWindow: same job file, same worker,
    # the log tailed into the console with the same color coding. No
    # cancel path here: closing the console abandons the MENU only; the
    # worker finishes its current work on its own.
    param([array]$Plan)
    $runStamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $logFile  = Join-Path $script:LogDir "AppsDeploy_$runStamp.log"
    $jobFile  = Join-Path $script:LogDir "AppsDeploy_$runStamp.job.json"
    # A chosen alternate install method rides each step to the worker.
    foreach ($st in @($Plan)) {
        if ($st.Action -ne 'Uninstall') {
            $mth = Get-AppMethodChoice -Name ([string]$st.Name)
            if ($mth) { $st.Method = $mth }
        }
    }
    @{ Interactive = $false; Steps = $Plan } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $jobFile -Encoding UTF8
    $modeNote = if ($LocalTest) { ' -- LOCAL TEST MODE (running the files in ' + $script:AppRoot + ', no GitHub involved)' } else { '' }
    Set-Content -LiteralPath $logFile -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [INFO] Log file: $logFile$modeNote (console mode)" -Encoding UTF8

    $workerArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$($script:WorkerPath)`" -JobFile `"$jobFile`" -LogFile `"$logFile`" -ManifestPath `"$ManifestPath`""
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:PsExe
    $psi.Arguments = $workerArgs
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $worker = [System.Diagnostics.Process]::Start($psi)
    $null = $worker.Handle

    $colors = @{
        INFO    = [ConsoleColor]::Gray
        WARN    = [ConsoleColor]::Yellow
        ERROR   = [ConsoleColor]::Red
        SUCCESS = [ConsoleColor]::Green
        CMD     = [ConsoleColor]::Cyan
    }
    $pos = 0; $tailBuf = ''; $done = $false; $doneCode = 1; $exitSeen = $null
    while ($true) {
        Start-Sleep -Milliseconds 300
        $buf = $null
        try {
            $fs = [System.IO.File]::Open($logFile, 'Open', 'Read', 'ReadWrite')
            try {
                if ($fs.Length -gt $pos) {
                    $fs.Position = $pos
                    $buf = New-Object byte[] ($fs.Length - $pos)
                    [void]$fs.Read($buf, 0, $buf.Length)
                    $pos = $fs.Length
                }
            } finally { $fs.Close() }
        } catch {}
        if ($buf) {
            $text = $tailBuf + [System.Text.Encoding]::UTF8.GetString($buf)
            $parts = $text -split "`r?`n", -1
            $tailBuf = $parts[-1]
            for ($k = 0; $k -lt $parts.Count - 1; $k++) {
                $line = $parts[$k]
                if (-not $line) { continue }
                if ($line -match '^::STEP::(\d+)/(\d+)::(.+?)::(Install|Uninstall|Update|Repair)$') {
                    Write-Con ("--- Step {0} of {1}: {2} {3} ---" -f $Matches[1], $Matches[2], $Matches[4], $Matches[3]) White
                    continue
                }
                if ($line -match '^::RESULT::') { continue }
                if ($line -match '^::RESTART::') { continue }
                if ($line -match '^::DONE::(\d+)$') { $done = $true; $doneCode = [int]$Matches[1]; continue }
                if ($line -match '^::ASK::(\d+)::(.+)$') {
                    # Another installation is in progress: ask whether to
                    # try again. Y / N, or 10 minutes of nothing = AUTO
                    # (the worker tries once on its own).
                    $askId = $Matches[1]
                    Write-Con ("  Try {0} again? Press Y when the other installation is done, N to skip it. (10 minutes with no answer = try again once.)" -f $Matches[2]) Yellow
                    $ans = 'AUTO'
                    $askEnd = (Get-Date).AddSeconds(600)
                    try {
                        while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) }
                        while ((Get-Date) -lt $askEnd) {
                            if ([Console]::KeyAvailable) {
                                $k = [Console]::ReadKey($true)
                                if ($k.KeyChar -in @('y', 'Y')) { $ans = 'YES'; break }
                                if ($k.KeyChar -in @('n', 'N')) { $ans = 'NO'; break }
                            } else { Start-Sleep -Milliseconds 200 }
                        }
                    } catch {
                        # No key polling on this console: plain prompt.
                        $typed = (Read-Host '  Try again? (Y/n)').Trim()
                        $ans = if ($typed -match '^(n|no)$') { 'NO' } else { 'YES' }
                    }
                    try { Set-Content -LiteralPath ($logFile + '.retry') -Value ('{0}:{1}' -f $askId, $ans) -Encoding ASCII } catch {}
                    continue
                }
                $color = [ConsoleColor]::Gray
                if ($line -match '^\[[^\]]+\]\s+\[(\w+)\]') {
                    $lvl = $Matches[1]
                    if ($colors.ContainsKey($lvl)) { $color = $colors[$lvl] }
                }
                Write-Con $line $color
            }
        }
        if ($done) { break }
        if ($worker.HasExited) {
            # Same 3-second DONE-vs-exit grace the GUI uses.
            if (-not $exitSeen) { $exitSeen = Get-Date; continue }
            if (((Get-Date) - $exitSeen).TotalSeconds -lt 3) { continue }
            Write-Con "The worker process ended unexpectedly (exit $($worker.ExitCode)) without finishing the run." Red
            break
        }
    }
    if ($doneCode -eq 0) { Write-Con "Run complete. Full log: $logFile" Green }
    else { Write-Con "Run finished with FAILURES -- see above. Full log: $logFile" Red }
}

function Show-ConsoleMenu {
    Write-Con ""
    Write-Con ("=== RWW Apps Deploy{0} -- CONSOLE MODE ===" -f $script:TitleSuffix) Cyan
    Write-Con "This desktop cannot display the normal windows, so here is the same tool as a text menu." DarkGray

    $apps = @($script:AppManifest)
    $baseline = @{}; $selected = @{}; $variantSel = @{}; $repairSel = @{}
    $updateSel = @{}   # app name -> $true while an update is queued
    $updTarget = @{}   # app name -> chosen @{ Version; Id }, or $null for the newest
    $instVer = @{}     # app name -> installed version
    $latest = @{}      # winget package id -> newest published version
    foreach ($app in $apps) {
        if ($app.ContainsKey('Variants')) { $variantSel[$app.Name] = [string]$app.Variants.Default }
    }

    # Same display order as the GUI: declared category order, apps A-Z.
    $present = @($apps | ForEach-Object { $_.Category } | Select-Object -Unique)
    $catOrder = @()
    foreach ($cat in @($script:CategoryOrder)) { if ($cat -in $present) { $catOrder += $cat } }
    foreach ($cat in ($present | Where-Object { $_ -notin $catOrder } | Sort-Object)) { $catOrder += $cat }
    $ordered = @()
    foreach ($cat in $catOrder) {
        $ordered += @($apps | Where-Object { $_.Category -eq $cat } | Sort-Object { $_.Name })
    }

    $rescanState = {
        Write-Con "Scanning installed state..." Cyan
        try { Start-ScanCache } catch {}
        foreach ($app in $apps) {
            $inst = $false
            try { $inst = [bool](& $app.Detect) } catch {}
            $baseline[$app.Name] = $inst
            $selected[$app.Name] = $inst
            $repairSel[$app.Name] = $false
            $updateSel[$app.Name] = $false
            $updTarget[$app.Name] = $null
            $instVer[$app.Name] = if ($inst) { Get-AppInstalledVersion -App $app } else { $null }
        }
        # Newest published versions, read from winget's index file (no
        # winget client needed, so this works as SYSTEM too). The index
        # is cached for hours, so repeat scans cost nothing.
        $ids = @($apps | ForEach-Object { Get-AppLatestId $_ } | Where-Object { $_ } | Select-Object -Unique)
        if ($ids.Count -gt 0) {
            Write-Con "Checking latest versions..." Cyan
            $lr = Get-WingetLatestVersions -Ids $ids
            if ($lr['__status'] -ne 'failed') {
                $latest.Clear()
                foreach ($k in @($lr.Keys)) { if ($k -notlike '__*') { $latest[$k] = $lr[$k] } }
            }
            if ($lr['__status'] -eq 'failed') { Write-Con ("  Latest versions unavailable: " + $lr['__detail']) Yellow }
            elseif ($lr['__status'] -eq 'stale') { Write-Con ("  Latest versions: " + $lr['__detail']) Yellow }
        }
    }
    & $rescanState

    while ($true) {
        Write-Con ""
        $i = 0
        $lastCat = ''
        foreach ($app in $ordered) {
            $i++
            if ($app.Category -ne $lastCat) {
                $lastCat = $app.Category
                Write-Con ("  -- {0} --" -f $lastCat) Cyan
            }
            $mark  = if ($selected[$app.Name]) { '[X]' } else { '[ ]' }
            $iv = [string]$instVer[$app.Name]
            $state = if ($baseline[$app.Name]) { if ($iv) { "(installed $iv)" } else { '(installed)' } } else { '(not installed)' }
            # Latest version beside it, flagged when newer than installed.
            $lid = Get-AppLatestId $app
            $lv = if ($lid) { [string]$latest[$lid] } else { '' }
            if ($lv) {
                $cmp = if ($baseline[$app.Name] -and $iv) { Compare-VersionLoose $iv $lv } else { $null }
                if ($null -ne $cmp -and $cmp -lt 0) { $state += " -> $lv AVAILABLE" }
                elseif ($null -ne $cmp) { $state += ' (up to date)' }
                else { $state += " (latest $lv)" }
            }
            $extra = ''
            if ($variantSel.ContainsKey($app.Name)) { $extra = ('  [{0}: {1}]' -f $app.Variants.Label, $variantSel[$app.Name]) }
            $mNames = @(Get-AppMethodNames $app)
            if ($mNames.Count -gt 1) {
                $mNow = Get-AppMethodChoice -Name $app.Name
                $extra += ('  [Method: {0}]' -f $(if ($mNow) { $mNow } else { $mNames[0] }))
            }
            $pend = ''
            $col = [ConsoleColor]::Gray
            if ($selected[$app.Name] -and -not $baseline[$app.Name]) { $pend = '  << will be INSTALLED'; $col = [ConsoleColor]::Green }
            elseif (-not $selected[$app.Name] -and $baseline[$app.Name]) { $pend = '  << will be UNINSTALLED'; $col = [ConsoleColor]::Yellow }
            elseif ($updateSel[$app.Name]) {
                $pend = if ($updTarget[$app.Name]) { '  << will be UPDATED to ' + [string]$updTarget[$app.Name].Version } else { '  << will be UPDATED to the latest' }
                $col = [ConsoleColor]::Cyan
            }
            elseif ($repairSel[$app.Name]) { $pend = '  << will be REPAIRED'; $col = [ConsoleColor]::Cyan }
            Write-Con ("  {0,3}. {1} {2} {3}{4}{5}" -f $i, $mark, $app.Name, $state, $extra, $pend) $col
        }
        Write-Con ""
        Write-Con "  Toggle: numbers (e.g. 3 or 3,7,12) | V <num> = choose an app's option (Automate site, install method)" DarkGray
        Write-Con "  U <num> = queue an update of that app | E <num> = queue a repair (re-run its installer)" DarkGray
        Write-Con "  F = apply a profile | R = rescan | P = proceed | Q = quit" DarkGray
        $cmd = (Read-Host 'Command').Trim()

        if ($cmd -match '^[Qq]$') { return }
        elseif ($cmd -match '^[Rr]$') { & $rescanState; continue }
        elseif ($cmd -match '^[Uu]\s*(\d+)$') {
            # Per-app update toggle (console twin of the row's Update
            # button; it replaced the old update-everything command).
            $n = [int]$Matches[1]
            if ($n -lt 1 -or $n -gt $ordered.Count) { Write-Con "  No such entry." Yellow; continue }
            $uApp = $ordered[$n - 1]
            $name = $uApp.Name
            if (-not $baseline[$name]) { Write-Con "  $name is not installed -- toggle it to install instead." Yellow; continue }
            if (-not $selected[$name]) { Write-Con "  $name is set to be UNINSTALLED -- toggle it back on first if you meant to update it." Yellow; continue }
            if (-not (Test-AppUpdatable $uApp)) { Write-Con "  $name is not updated by this tool (it manages its own updates, or is not winget-installed)." Yellow; continue }
            $updateSel[$name] = -not $updateSel[$name]
            $updTarget[$name] = $null
            if ($updateSel[$name]) {
                $repairSel[$name] = $false   # one or the other
                # Offer the versions to go to. Latest is the default
                # (just press Enter); any other newer version can be
                # picked by number.
                $uLid = Get-AppLatestId $uApp
                $uLatest = if ($uLid) { [string]$latest[$uLid] } else { '' }
                Write-Con "  Looking up available versions..." Cyan
                $vl = Get-WingetVersionList -Ids @(Get-AppVersionSourceIds $uApp)
                $opts = @()
                if ($vl['__status'] -eq 'ok') {
                    $opts = @(Select-UpgradeChoices -Versions $vl['Versions'] -InstalledVersion ([string]$instVer[$name]) | Where-Object { $_ -and ([string]$_.Version -ne $uLatest) })
                } else {
                    Write-Con ("  The version list could not be loaded (" + $vl['__detail'] + ") -- only the latest is offered.") Yellow
                }
                if ($opts.Count -gt 0) {
                    Write-Con ("    0. Latest" + $(if ($uLatest) { " ($uLatest)" } else { '' }) + "   [default]")
                    for ($p = 0; $p -lt $opts.Count; $p++) { Write-Con ("  {0,3}. {1}" -f ($p + 1), $opts[$p].Version) }
                    $pick = (Read-Host '  Version number (Enter = latest)').Trim()
                    if ($pick -match '^\d+$' -and [int]$pick -ge 1 -and [int]$pick -le $opts.Count) {
                        $updTarget[$name] = $opts[[int]$pick - 1]
                    }
                }
            }
            continue
        }
        elseif ($cmd -match '^[Uu]$') {
            Write-Con "  Updates are per app now: U <num> queues one (e.g. U 3), then P to proceed." Yellow
            continue
        }
        elseif ($cmd -match '^[Ff]$') {
            $profiles = @($script:Profiles)
            if ($profiles.Count -eq 0) { Write-Con "  No profiles are defined." Yellow; continue }
            for ($p = 0; $p -lt $profiles.Count; $p++) { Write-Con ("  {0}. {1}" -f ($p + 1), $profiles[$p].Name) }
            $pick = (Read-Host '  Profile number (blank cancels)').Trim()
            if ($pick -match '^\d+$' -and [int]$pick -ge 1 -and [int]$pick -le $profiles.Count) {
                foreach ($app in $apps) { $selected[$app.Name] = [bool]$baseline[$app.Name] }
                $unknown = @()
                foreach ($n in @($profiles[[int]$pick - 1].Apps)) {
                    if ($selected.ContainsKey($n)) { $selected[$n] = $true } else { $unknown += $n }
                }
                if ($unknown.Count -gt 0) { Write-Con ("  Profile names not in the manifest: " + ($unknown -join ', ')) Yellow }
            }
            continue
        }
        elseif ($cmd -match '^[Ee]\s*(\d+)$') {
            $n = [int]$Matches[1]
            if ($n -lt 1 -or $n -gt $ordered.Count) { Write-Con "  No such entry." Yellow; continue }
            $name = $ordered[$n - 1].Name
            if (-not $baseline[$name]) { Write-Con "  $name is not installed -- there is nothing to repair (toggle it to install instead)." Yellow; continue }
            if (-not $selected[$name]) { Write-Con "  $name is set to be UNINSTALLED -- toggle it back on first if you meant to repair it." Yellow; continue }
            $repairSel[$name] = -not $repairSel[$name]
            if ($repairSel[$name]) { $updateSel[$name] = $false; $updTarget[$name] = $null }   # one or the other
            continue
        }
        elseif ($cmd -match '^[Vv]\s*(\d+)$') {
            $n = [int]$Matches[1]
            if ($n -lt 1 -or $n -gt $ordered.Count) { Write-Con "  No such entry." Yellow; continue }
            $app = $ordered[$n - 1]
            $mNames = @(Get-AppMethodNames $app)
            if (-not $app.ContainsKey('Variants') -and $mNames.Count -gt 1) {
                # Install method: the first entry is the default.
                for ($p = 0; $p -lt $mNames.Count; $p++) { Write-Con ("  {0}. {1}{2}" -f ($p + 1), $mNames[$p], $(if ($p -eq 0) { '  (default)' } else { '' })) }
                $pick = (Read-Host "  Install method number (blank cancels)").Trim()
                if ($pick -match '^\d+$' -and [int]$pick -ge 1 -and [int]$pick -le $mNames.Count) {
                    Set-AppMethodChoice -Name $app.Name -Method ([string]$mNames[[int]$pick - 1])
                    # The method decides what can be updated and which
                    # version is newest: clear a queued update and read
                    # the newest version for the new method's package.
                    $updateSel[$app.Name] = $false; $updTarget[$app.Name] = $null
                    $mLid = Get-AppLatestId $app
                    if ($mLid -and -not $latest[$mLid]) {
                        $mLr = Get-WingetLatestVersions -Ids @($mLid)
                        if ($mLr['__status'] -ne 'failed' -and $mLr[$mLid]) { $latest[$mLid] = $mLr[$mLid] }
                    }
                }
                continue
            }
            if (-not $app.ContainsKey('Variants')) { Write-Con "  That app has no options to choose." Yellow; continue }
            $choices = @(Get-AppVariantChoices $app)
            for ($p = 0; $p -lt $choices.Count; $p++) { Write-Con ("  {0}. {1}" -f ($p + 1), $choices[$p]) }
            $pick = (Read-Host ("  {0} number (blank cancels)" -f $app.Variants.Label)).Trim()
            if ($pick -match '^\d+$' -and [int]$pick -ge 1 -and [int]$pick -le $choices.Count) {
                $variantSel[$app.Name] = [string]$choices[[int]$pick - 1]
            }
            continue
        }
        elseif ($cmd -match '^\d[\d,\s]*$') {
            foreach ($tok in ($cmd -split '[,\s]+' | Where-Object { $_ })) {
                $n = [int]$tok
                if ($n -ge 1 -and $n -le $ordered.Count) {
                    $name = $ordered[$n - 1].Name
                    $selected[$name] = -not $selected[$name]
                    # Turning a row into an uninstall clears any queued
                    # repair -- the two are mutually exclusive.
                    if (-not $selected[$name]) { $repairSel[$name] = $false; $updateSel[$name] = $false; $updTarget[$name] = $null }
                }
            }
            continue
        }
        elseif ($cmd -match '^[Pp]$') {
            $installs = @(); $uninstalls = @(); $updates = @(); $repairs = @()
            foreach ($app in $ordered) {
                $want = [bool]$selected[$app.Name]; $have = [bool]$baseline[$app.Name]
                if ($want -and -not $have) { $installs += $app.Name }
                elseif (-not $want -and $have) { $uninstalls += $app.Name }
                elseif ($want -and $have -and $updateSel[$app.Name]) { $updates += $app.Name }
                elseif ($want -and $have -and $repairSel[$app.Name]) { $repairs += $app.Name }
            }
            if ($installs.Count -eq 0 -and $uninstalls.Count -eq 0 -and $updates.Count -eq 0 -and $repairs.Count -eq 0) {
                Write-Con "  Nothing to do -- every selection already matches this machine and no updates or repairs are queued." Yellow
                continue
            }
            $abort = $false
            foreach ($app in $ordered) {
                if (($app.Name -in $installs -or $app.Name -in $repairs) -and $app.ContainsKey('Variants') -and $app.Variants.WarnOnDefault -and
                    [string]$variantSel[$app.Name] -eq [string]$app.Variants.Default) {
                    $actWord = if ($app.Name -in $repairs) { 'repair (reinstall)' } else { 'install' }
                    $ans = Read-Host ("  {0} will {1} with the DEFAULT {2} '{3}'. Is that right? (y/N)" -f $app.Name, $actWord, $app.Variants.Label, $variantSel[$app.Name])
                    if ($ans -notmatch '^[Yy]') { $abort = $true; break }
                }
            }
            if ($abort) { continue }
            if ($installs.Count -gt 0)   { Write-Con ("  INSTALL:   " + ($installs -join ', ')) Green }
            if ($uninstalls.Count -gt 0) { Write-Con ("  UNINSTALL: " + ($uninstalls -join ', ')) Yellow }
            if ($updates.Count -gt 0) {
                $updShow = @(foreach ($un in $updates) { if ($updTarget[$un]) { '{0} (to {1})' -f $un, $updTarget[$un].Version } else { "$un (to the latest)" } })
                Write-Con ("  UPDATE:    " + ($updShow -join ', ')) Cyan
            }
            if ($repairs.Count -gt 0)    { Write-Con ("  REPAIR:    " + ($repairs -join ', ')) Cyan }
            $ans = Read-Host '  Proceed? (y/N)'
            if ($ans -notmatch '^[Yy]') { continue }

            $needShare = $false
            $odtCached = Test-Path -LiteralPath (Join-Path $env:ProgramData 'RWW\AppsDeploy\Stage\odt-setup.exe')
            foreach ($app in $ordered) {
                if ($app.Name -notin @($installs + $uninstalls + $repairs)) { continue }
                # Repairs re-run the INSTALL spec, so they share its needs.
                $action = if ($app.Name -in $uninstalls) { 'Uninstall' } else { 'Install' }
                $spec = $app[$action]
                if (-not ($spec -is [hashtable] -and ($spec.Engine -eq 'Odt' -or $spec.NeedsShare))) { continue }
                if ($action -eq 'Uninstall' -and $spec.Engine -eq 'Odt' -and $odtCached) { continue }
                if ($spec.SkipShareIfPresent -and (Test-Path -LiteralPath $spec.SkipShareIfPresent -ErrorAction SilentlyContinue)) { continue }
                $needShare = $true
                break
            }
            if ($needShare -and -not (Ensure-ShareAccessConsole)) { continue }

            $steps = @()
            foreach ($n2 in $uninstalls) { $steps += @{ Name = $n2; Action = 'Uninstall' } }
            foreach ($n2 in $installs) {
                $step = @{ Name = $n2; Action = 'Install' }
                if ($variantSel.ContainsKey($n2)) { $step.Variant = $variantSel[$n2] }
                $steps += $step
            }
            foreach ($n2 in $updates) {
                $step = @{ Name = $n2; Action = 'Update' }
                if ($updTarget[$n2]) { $step.Version = [string]$updTarget[$n2].Version; $step.VersionId = [string]$updTarget[$n2].Id; $step.Expect = [string]$updTarget[$n2].Version }
                else {
                    $eApp = $apps | Where-Object { $_.Name -eq $n2 } | Select-Object -First 1
                    $eId = if ($eApp) { Get-AppLatestId $eApp } else { $null }
                    if ($eId -and $latest[$eId]) { $step.Expect = [string]$latest[$eId] }
                }
                $steps += $step
            }
            foreach ($n2 in $repairs) {
                $step = @{ Name = $n2; Action = 'Repair' }
                if ($variantSel.ContainsKey($n2)) { $step.Variant = $variantSel[$n2] }
                $steps += $step
            }
            Invoke-ConsoleRun -Plan $steps
            & $rescanState
            continue
        }
        else {
            Write-Con "  Unrecognized command." Yellow
        }
    }
}

# Engage console mode: explicitly via -ConsoleMode, or automatically on
# any desktop that is not 'Default' (Backstage runs on its own hidden
# desktop).
$script:DesktopName = Get-CurrentDesktopName
if ($ConsoleMode -or ($script:DesktopName -and $script:DesktopName -ne 'Default')) {
    Write-Host ""
    Write-Host "Desktop '$($script:DesktopName)' cannot display the normal windows -- using the console menu." -ForegroundColor Yellow
    Show-ConsoleMenu
    foreach ($unc in $script:ShareMappedTo) {
        [void](Invoke-HiddenExe -FilePath 'net.exe' -Arguments ('use "{0}" /delete /y' -f $unc))
    }
    exit 0
}

# The console window usually belongs to the launcher .bat (cmd stays
# attached, waiting to pause on a non-zero exit), so it is minimized
# FIRST -- detaching alone left the bat's window sitting open on screen
# (CONFIRMED). It closes as before when the bat finishes after the app
# exits; if a Terminal uninstall kills the hosted console mid-run, it
# now takes only the idle bat with it, never the detached UI.
try {
    Add-Type -Name ConsoleUtil -Namespace RWW -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")]  public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
[DllImport("kernel32.dll")] public static extern bool FreeConsole();
'@ -ErrorAction Stop
    $consoleHwnd = [RWW.ConsoleUtil]::GetConsoleWindow()
    if ($consoleHwnd -ne [IntPtr]::Zero) {
        [void][RWW.ConsoleUtil]::ShowWindow($consoleHwnd, 6)   # 6 = SW_MINIMIZE
    }
    [void][RWW.ConsoleUtil]::FreeConsole()
} catch {}

# The menu reopens only when the Style dropdown asked for it.
do {
    $script:ReopenMenu = $false
    Show-SelectionWindow
} while ($script:ReopenMenu)

# Drop any share connection this session established (credentials were
# never persisted; this just tidies the connection itself).
foreach ($unc in $script:ShareMappedTo) {
    [void](Invoke-HiddenExe -FilePath 'net.exe' -Arguments ('use "{0}" /delete /y' -f $unc))
}
exit 0
