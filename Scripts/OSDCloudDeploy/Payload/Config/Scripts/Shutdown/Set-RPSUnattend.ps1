<#
STAGE 2 of 4 - runs in WinPE, after Windows has been applied to C: and before the restart.

Takes the answers from stage 1 ($Global:RPSDeploy) and prepares the new Windows:
  1. Writes the answer file C:\Windows\Panther\RPS-Unattend.xml, which
       - sets the computer name and time zone,
       - enables the built-in Administrator and sets its password,
       - hides the first-run (OOBE) screens and signs in as Administrator automatically.
  2. Saves the non-secret choices to C:\ProgramData\RWW\OSDCloud\deploy.json for stage 3.
  3. Copies the installers from the USB to C:, so the USB can be unplugged once
     Windows starts (stage 3 still looks on the USB if this copy is missing).
  4. If this deployment is running over Wi-Fi: saves the Wi-Fi connection to
     C:\ProgramData\RWW\OSDCloud\WiFi so stage 3 can reconnect the new Windows.
     That file holds the Wi-Fi password in plain text; stage 3 deletes it as soon as it has used it.

The Administrator password sits in the answer file until stage 4 deletes it.
Never leave a half-deployed machine lying around: finish it or wipe it.

OSDCloud runs EVERY .ps1 it finds under OSDCloud\Config\Scripts\Shutdown (subfolders
included), so keep exactly one script in this folder.

Log: C:\ProgramData\RWW\OSDCloud\Logs\1-WinPE.log
#>

$root = 'C:\ProgramData\RWW\OSDCloud'
New-Item -ItemType Directory -Force -Path "$root\Logs" | Out-Null
$log = "$root\Logs\1-WinPE.log"
function Write-Log { param([string]$m) Add-Content -Path $log -Value "$(Get-Date -Format s) $m"; Write-Host $m }

$deploy = $Global:RPSDeploy
if (-not $deploy) { $deploy = @{ ComputerName = $null; AdminPassword = $null; TimeZone = 'Pacific Standard Time' } }
$name = $deploy.ComputerName
$tz   = $deploy.TimeZone
$pw   = $deploy.AdminPassword
$usbConfig = Split-Path (Split-Path $PSScriptRoot)           # <USB>:\OSDCloud\Config

# ---- 2. Choices for stage 3 (no password in here) ---------------------------
try {
    @{
        ComputerName = $name
        TimeZone     = $tz
        ImagedAt     = (Get-Date -Format s)
    } | ConvertTo-Json | Set-Content -Path "$root\deploy.json" -Encoding ASCII
    Write-Log "Saved deploy.json (name '$name')"
}
catch { Write-Log "FAILED to save deploy.json: $_" }

# ---- 3. Installers: USB -> C: ------------------------------------------------
try {
    $src = Join-Path $usbConfig 'Installers'
    if (Test-Path $src) {
        New-Item -ItemType Directory -Force -Path "$root\Installers" | Out-Null
        foreach ($dir in Get-ChildItem $src -Directory) {
            if ($dir.Name -eq 'Automate') { continue }     # left over on USBs built before v2.7; the agent is installed with AppsDeploy now
            Copy-Item -Path $dir.FullName -Destination "$root\Installers" -Recurse -Force -ErrorAction Stop
        }
        Write-Log "Copied installers from $src to $root\Installers"
    }
    else { Write-Log "No installers folder at $src" }
}
catch { Write-Log "Installer copy failed (stage 3 will look on the USB instead): $_" }

# ---- 4. Wi-Fi connection: WinPE -> the new Windows ---------------------------
# Only a Wi-Fi capable USB (built with the Wi-Fi option) has anything to save here.
try {
    $wifi = "$root\WiFi"
    New-Item -ItemType Directory -Force -Path $wifi | Out-Null
    & netsh.exe wlan export profile key=clear folder="$wifi" 2>&1 | Out-Null
    # OSDCloud's own Wi-Fi menu also leaves the connection it made in the temp folder.
    $osdProfile = Join-Path $env:TEMP 'WiFiProfile.xml'
    if (-not (Get-ChildItem $wifi -Filter '*.xml' -ErrorAction SilentlyContinue) -and (Test-Path $osdProfile)) { Copy-Item $osdProfile -Destination $wifi -Force }
    $saved = @(Get-ChildItem $wifi -Filter '*.xml' -ErrorAction SilentlyContinue)
    if ($saved) { Write-Log "Saved $($saved.Count) Wi-Fi connection(s) for the first boot" }
    else { Remove-Item $wifi -Recurse -Force -ErrorAction SilentlyContinue; Write-Log 'No Wi-Fi connection in use (wired deployment)' }
}
catch { Write-Log "Could not save the Wi-Fi connection (a Wi-Fi-only computer will have no network at first boot): $_" }

# ---- 1. Answer file ----------------------------------------------------------
if (-not $name) { Write-Log 'Dialog was skipped: no answer file written, Windows shows its normal first-run screens'; return }

try {
    $hdr = ' processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"'
    function New-Component { param([string]$Component, [string]$Body) return ('<component name="' + $Component + '"' + $hdr + '>' + $Body + '</component>') }

    # "specialize" pass: runs once on first boot, before any sign-in.
    $nameOnly = New-Component 'Microsoft-Windows-Shell-Setup' ('<ComputerName>' + $name + '</ComputerName>')
    $spec = New-Component 'Microsoft-Windows-Shell-Setup' ('<ComputerName>' + $name + '</ComputerName><TimeZone>' + $tz + '</TimeZone>')
    $oobe = ''
    if ($pw) {
        $p = [System.Security.SecurityElement]::Escape($pw)
        $spec += New-Component 'Microsoft-Windows-Deployment' '<RunSynchronous><RunSynchronousCommand wcm:action="add"><Order>1</Order><Path>net user administrator /active:yes</Path></RunSynchronousCommand></RunSynchronous>'
        # "oobeSystem" pass: language, hidden first-run screens, Administrator password, automatic sign-in.
        $intl = New-Component 'Microsoft-Windows-International-Core' '<InputLocale>en-US</InputLocale><SystemLocale>en-US</SystemLocale><UILanguage>en-US</UILanguage><UserLocale>en-US</UserLocale>'
        $shell = New-Component 'Microsoft-Windows-Shell-Setup' ('<AutoLogon><Enabled>true</Enabled><Username>Administrator</Username><Password><Value>' + $p + '</Value><PlainText>true</PlainText></Password><LogonCount>20</LogonCount></AutoLogon><OOBE><HideEULAPage>true</HideEULAPage><HideLocalAccountScreen>true</HideLocalAccountScreen><HideOEMRegistrationScreen>true</HideOEMRegistrationScreen><HideOnlineAccountScreens>true</HideOnlineAccountScreens><HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE><ProtectYourPC>3</ProtectYourPC></OOBE><UserAccounts><AdministratorPassword><Value>' + $p + '</Value><PlainText>true</PlainText></AdministratorPassword></UserAccounts>')
        $oobe = '<settings pass="oobeSystem">' + $intl + $shell + '</settings>'
    }
    $xml = '<?xml version="1.0" encoding="utf-8"?><unattend xmlns="urn:schemas-microsoft-com:unattend"><settings pass="specialize">' + $spec + '</settings>' + $oobe + '</unattend>'
    [void][xml]$xml                                          # stops here if the XML is not well-formed

    # Windows Setup reads the answer file named in HKLM\SYSTEM\Setup\UnattendFile of the NEW Windows.
    & reg.exe load HKLM\TempSYSTEM 'C:\Windows\System32\Config\SYSTEM' | Out-Null
    $existing = $null
    $q = (& reg.exe query HKLM\TempSYSTEM\Setup /v UnattendFile 2>$null) -join "`n"
    if ($q -match 'REG_SZ\s+(.+)') { $existing = $Matches[1].Trim() }

    if ($existing -and (Test-Path $existing)) {
        # OSDCloud already set an answer file (not the case in a normal run): add only the name to it.
        $text = Get-Content -Path $existing -Raw
        if ($text -match 'Microsoft-Windows-Shell-Setup') { Write-Log "$existing already has a Shell-Setup component; left unchanged" }
        else {
            $text = $text -replace '(?s)(<settings pass="specialize">.*?)(</settings>)', ('${1}' + $nameOnly + '${2}')
            [void][xml]$text
            [System.IO.File]::WriteAllText($existing, $text, (New-Object System.Text.UTF8Encoding($false)))
            Write-Log "Added ComputerName $name to $existing"
        }
        Write-Log 'Another answer file was already in use: the Administrator and first-run settings were NOT applied'
    }
    else {
        $path = 'C:\Windows\Panther\RPS-Unattend.xml'
        if (-not (Test-Path 'C:\Windows\Panther')) { New-Item -Path 'C:\Windows\Panther' -ItemType Directory -Force | Out-Null }
        [System.IO.File]::WriteAllText($path, $xml, (New-Object System.Text.UTF8Encoding($false)))
        & reg.exe add HKLM\TempSYSTEM\Setup /v UnattendFile /d $path /f | Out-Null
        Write-Log "Created $path (name $name, time zone $tz, Administrator and first-run skip: $([bool]$pw))"
    }
}
catch { Write-Log "FAILED to write the answer file: $_" }
finally { [gc]::Collect(); & reg.exe unload HKLM\TempSYSTEM | Out-Null }
