<#
Build-OSDCloudUSB.ps1 - turns a USB drive into a RANDYS OSDCloud deployment USB.

This is the WORKER: it does the work and prints what it is doing. It never asks questions.
Normally the window (Build-OSDCloudUSB-UI.ps1) collects the choices and starts this script.
It can also be run by hand from an administrator PowerShell, for example:

    .\Build-OSDCloudUSB.ps1 -DiskNumber 1 -Mode Wipe
    .\Build-OSDCloudUSB.ps1 -DiskNumber 1 -Mode Update -NoAppsDeploy -WiFi

What it does, in order:
  1. Reads the package (the Payload folder next to this script) and checks the chosen disk.
  2. If Wi-Fi was asked for: finds and downloads Intel's current Wi-Fi driver.
  3. Makes sure a boot environment (WinPE) exists on this PC. The first time, that means
     installing the Windows ADK and the OSD PowerShell module and building it (20-40 min).
     After that the saved build is reused and a USB takes a few minutes.
  4. Downloads the vendor installers named in Payload\...\Vendors\*.ps1 and checks them,
     and the Apps Deploy menu launcher (unless -NoAppsDeploy).
  5. Prepares the USB, then copies the boot files, scripts and installers onto it.
  6. Checks the result, and ejects the USB if asked (-Eject).

The USB installs Windows only. Apps - the ConnectWise Automate agent included - are installed
afterwards with the Apps Deploy menu, so this builder needs nothing from the company network.

Nothing is erased until every download and the boot environment have succeeded.
Exit code: 0 = good, 2 = built but the check found problems, 1 = stopped with an error.
#>
[CmdletBinding()]
param(
    [int]$DiskNumber = -1,                           # the USB's disk number (see Get-Disk)
    [ValidateSet('Update', 'Wipe')][string]$Mode,    # Update keeps cached Windows images; Wipe erases the drive
    [string]$ExpectDisk,                             # safety: the disk's fingerprint as the window saw it
    [switch]$NoAppsDeploy,                           # leave the Apps Deploy menu launcher off this USB
    [string[]]$SkipVendor = @(),                     # vendor update tools to leave off, e.g. -SkipVendor Dell
    [switch]$WiFi,                                   # Wi-Fi capable boot environment (see README: not yet proven)
    [switch]$RebuildWinPE,                           # build a fresh boot environment even if a saved one exists
    [switch]$Eject,                                  # afterwards, safely eject the USB so it can simply be pulled out
    [switch]$Cleanup,                                # afterwards, remove the saved build files from this PC
    [switch]$NoTranscript,                           # the window sets this: it already captures all output
    [switch]$DefinitionsOnly                         # load settings and functions, then stop (used by the window)
)

$Version = '2.12'

# ================================ SETTINGS ====================================
$Settings = @{
    # Kept on this PC between runs so the next USB is quick (-Cleanup removes them).
    WorkRoot    = "$env:ProgramData\RWW\OSDCloudUSB"         # Cache\ (installers), IntelWiFi\, Logs\
    Workspace   = 'C:\OSDCloud'                              # OSDCloud's WinPE workspace

    # Driver sets every boot environment gets. Vendor modules add their own (WinPECloudDrivers).
    # 'WiFi' is deliberately not here: OSDCloud's own Intel Wi-Fi link is out of date. See IntelWiFiPage.
    WinPECloudDrivers = @('USB')
    # The driver sets are downloaded once and kept in <WorkRoot>\BootDrivers; a saved set is
    # refreshed when it is older than this, or when a fresh boot environment is asked for.
    BootDriverMaxAgeDays = 30
    # Optional: put extra WinPE drivers (extracted .inf folders) here and they are added too.
    ExtraWinPEDrivers = "$env:ProgramData\RWW\OSDCloudUSB\WinPEDrivers"

    # Wi-Fi option. Intel's "Wi-Fi drivers for IT administrators" page: the builder reads the
    # current driver's download link from it, so there is no version number to keep up to date.
    IntelWiFiPage = 'https://www.intel.com/content/www/us/en/download/18231/intel-proset-wireless-software-and-wi-fi-drivers-for-it-administrators.html'
    # Wi-Fi needs a boot image made from this PC's Windows Recovery Environment (plain WinPE has no
    # Wi-Fi support at all). OSDCloud keeps that as a second, named template.
    WiFiTemplate  = 'RWW-WinRE'

    # Windows ADK 10.1.26100 and its WinPE add-on (links from Microsoft's "Download and install the Windows ADK" page).
    AdkUrl      = 'https://go.microsoft.com/fwlink/?linkid=2289980'
    AdkWinPEUrl = 'https://go.microsoft.com/fwlink/?linkid=2289981'

    # Apps Deploy menu: only its launcher goes on the USB. The launcher downloads the current
    # menu from GitHub every time it is run, so the USB never carries an out-of-date menu.
    AppsDeployUrl = 'https://raw.githubusercontent.com/randysworldwide/rww-installers/main/Scripts/AppsDeploy2/AppsDeploy.bat'

    MinUsbGB = 16

    # The Apps Deploy launcher is also put in this folder on the USB's large partition, for
    # running the menu on any computer straight from the USB.
    AppsFolder = 'Application Deployment'

    # A USB older than this is flagged "update recommended" in the builder window and in the
    # deployment dialog. Updating refreshes the scripts, Dell Command Update, .NET and the boot files.
    UpdateAfterDays = 30
}
# ==============================================================================

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$ValidCloudDrivers = @('Dell', 'HP', 'IntelNet', 'LenovoDock', 'Surface', 'Nutanix', 'USB', 'VMware')
$UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36'   # Dell and Intel refuse requests without a browser name

function Say  { param([string]$Text) Write-Host $Text }
function Step { param([string]$Text) Write-Host ''; Write-Host "== $Text" -ForegroundColor Cyan }
function Warn { param([string]$Text) Write-Host "WARNING: $Text" -ForegroundColor Yellow }

function Invoke-Download {
    param([string]$Url, [string]$OutFile)
    $curl = "$env:windir\System32\curl.exe"
    if (-not (Test-Path $curl)) { throw 'curl.exe was not found (it ships with Windows 10 1803 and later).' }
    & $curl --fail --location --silent --show-error --retry 2 --user-agent $UserAgent --output $OutFile $Url
    if ($LASTEXITCODE -ne 0) { throw "Download failed (curl exit code $LASTEXITCODE): $Url" }
}

function Invoke-Robocopy {
    param([string]$Source, [string]$Destination, [string[]]$Options)
    & robocopy.exe $Source $Destination @Options /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "Copy failed (robocopy code $LASTEXITCODE): $Source -> $Destination" }
}

# ---- 1. Package files ---------------------------------------------------------
# Vendor modules are the same files the deployment uses; the builder only reads
# their Name, Description, WinPECloudDrivers, WinPEDriverPack and Files.
function Get-VendorModules {
    param([string]$PackageRoot)
    $list = @()
    foreach ($file in Get-ChildItem "$PackageRoot\Payload\Config\Scripts\SetupComplete\Vendors" -Filter '*.ps1' | Where-Object { $_.Name -notlike '_*' } | Sort-Object Name) {
        $v = & $file.FullName
        if ($v -isnot [hashtable] -or -not $v.Name -or -not $v.Match) { throw "Vendor module $($file.Name) must return a hashtable with Name and Match." }
        $v.ModuleFile = $file.Name
        $list += $v
    }
    return $list
}

# ---- 2. USB drive -------------------------------------------------------------
function Get-UsbDisks {
    foreach ($d in Get-Disk | Where-Object { $_.BusType -eq 'USB' } | Sort-Object Number) {
        $vols = @(Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue | Get-Volume -ErrorAction SilentlyContinue)
        $data = $vols | Where-Object { $_.FileSystemLabel -eq 'OSDCloudUSB' -and $_.DriveLetter } | Select-Object -First 1
        $boot = $vols | Where-Object { $_.FileSystemLabel -eq 'WinPE' -and $_.DriveLetter } | Select-Object -First 1
        $labels = @($vols | ForEach-Object { if ($_.DriveLetter) { "$($_.DriveLetter): $($_.FileSystemLabel)" } else { "(no letter) $($_.FileSystemLabel)" } }) -join ', '
        # One entry per partition for the window, e.g. "D: OSDCloudUSB  NTFS  56.6 GB (51.2 GB free)"
        $details = @($vols | ForEach-Object {
            $letter = $(if ($_.DriveLetter) { "$($_.DriveLetter):" } else { '(no letter)' })
            $label  = $(if ($_.FileSystemLabel) { $_.FileSystemLabel } else { '(no name)' })
            $fs     = $(if ($_.FileSystem) { $_.FileSystem } else { 'unformatted' })
            "{0} {1}  {2}  {3:0.#} GB ({4:0.#} GB free)" -f $letter, $label, $fs, ($_.Size / 1GB), ($_.SizeRemaining / 1GB)
        })
        # Windows images a deployment USB has cached (kept by Update, lost by Erase).
        $cached = $null
        if ($data) {
            $images = @(Get-ChildItem "$($data.DriveLetter):\OSDCloud\OS" -Recurse -File -Include '*.esd', '*.wim' -ErrorAction SilentlyContinue)
            $cached = @{ Count = $images.Count; GB = [math]::Round((($images | Measure-Object Length -Sum).Sum / 1GB), 1) }
        }
        $stamp = $null
        $ageDays = $null
        if ($data -and (Test-Path "$($data.DriveLetter):\OSDCloud\RWW-USB.json")) {
            try { $stamp = Get-Content "$($data.DriveLetter):\OSDCloud\RWW-USB.json" -Raw | ConvertFrom-Json } catch { }
            try { $ageDays = [int][math]::Floor(((Get-Date) - [datetime]$stamp.Built).TotalDays) } catch { }
        }
        [pscustomobject]@{
            Number      = $d.Number
            Fingerprint = "$($d.Size)-$("$($d.SerialNumber)" -replace '\W', '')"   # tells two drives apart if disk numbers shift
            Name        = $d.FriendlyName
            SizeGB      = [math]::Round($d.Size / 1GB, 1)
            Volumes     = $labels
            Details     = $details
            Cached      = $cached
            Serial      = "$($d.SerialNumber)".Trim()
            Protected   = [bool]($d.IsBoot -or $d.IsSystem)
            IsDeployUsb = [bool]($data -and $boot)
            DataLetter  = $(if ($data) { [string]$data.DriveLetter })
            BootLetter  = $(if ($boot) { [string]$boot.DriveLetter })
            Stamp       = $stamp
            AgeDays     = $ageDays                                      # days since it was last built or updated
        }
    }
}

# Why a disk cannot be used, or $null when it can.
function Test-UsbDisk {
    param($Usb)
    if (-not $Usb) { return 'it is not a USB drive that is plugged in right now' }
    if ($Usb.Protected) { return 'it holds Windows or boot files' }
    if ($Usb.SizeGB -lt $Settings.MinUsbGB) { return "it is smaller than $($Settings.MinUsbGB) GB" }
    if ($Usb.SizeGB -gt 2000) { return 'it is larger than 2000 GB' }
    return $null
}

# Same layout OSDCloud's own New-OSDCloudUSB makes: a large NTFS "OSDCloudUSB" partition
# for scripts/installers/cached images, and a 2 GB FAT32 "WinPE" partition to boot from.
function Initialize-Usb {
    param([int]$Number)
    $disk = Get-Disk -Number $Number
    if ($disk.BusType -ne 'USB' -or $disk.IsBoot -or $disk.IsSystem) { throw "Disk $Number is not a plain USB drive; refusing to erase it." }
    if (Get-Partition -DiskNumber $Number -ErrorAction SilentlyContinue) {
        Clear-Disk -Number $Number -RemoveData -RemoveOEM -Confirm:$false
    }
    $disk = Get-Disk -Number $Number
    if ($disk.PartitionStyle -eq 'RAW') { Initialize-Disk -Number $Number -PartitionStyle MBR }
    elseif ($disk.PartitionStyle -eq 'GPT') { Set-Disk -Number $Number -PartitionStyle MBR }
    $disk = Get-Disk -Number $Number
    New-Partition -DiskNumber $Number -Size ($disk.Size - 2GB) -AssignDriveLetter |
        Format-Volume -FileSystem NTFS -NewFileSystemLabel 'OSDCloudUSB' -Confirm:$false | Out-Null
    New-Partition -DiskNumber $Number -UseMaximumSize -IsActive -AssignDriveLetter |
        Format-Volume -FileSystem FAT32 -NewFileSystemLabel 'WinPE' -Confirm:$false | Out-Null

    # Wait until Windows shows both drive letters.
    for ($i = 0; $i -lt 15; $i++) {
        $usb = Get-UsbDisks | Where-Object { $_.Number -eq $Number }
        if ($usb.DataLetter -and $usb.BootLetter) { return $usb }
        Start-Sleep -Seconds 2
    }
    throw "Disk $Number was partitioned but Windows did not give both partitions a drive letter. Unplug it, plug it back in and choose Update."
}

# ---- 3. Boot environment (WinPE) ---------------------------------------------
function Install-BuildTools {
    $kit = "${env:ProgramFiles(x86)}\Windows Kits\10\Assessment and Deployment Kit"
    if (-not (Test-Path "$kit\Deployment Tools\amd64\DISM\dism.exe")) {
        Say 'Installing the Windows ADK deployment tools (several minutes)...'
        Invoke-Download $Settings.AdkUrl "$Temp\adksetup.exe"
        $p = Start-Process "$Temp\adksetup.exe" -ArgumentList '/quiet /norestart /features OptionId.DeploymentTools' -Wait -PassThru
        if (@(0, 3010) -notcontains $p.ExitCode) { throw "Windows ADK setup failed (exit code $($p.ExitCode))." }
    }
    if (-not (Test-Path "$kit\Windows Preinstallation Environment\amd64\en-us\winpe.wim")) {
        Say 'Installing the Windows PE add-on (downloads about 2 GB)...'
        Invoke-Download $Settings.AdkWinPEUrl "$Temp\adkwinpesetup.exe"
        $p = Start-Process "$Temp\adkwinpesetup.exe" -ArgumentList '/quiet /norestart /features OptionId.WindowsPreinstallationEnvironment' -Wait -PassThru
        if (@(0, 3010) -notcontains $p.ExitCode) { throw "Windows PE add-on setup failed (exit code $($p.ExitCode))." }
    }
    if (-not (Get-Module OSD -ListAvailable)) {
        Say 'Installing the OSD PowerShell module...'
        if (-not (Get-PackageProvider -Name NuGet -ListAvailable -ErrorAction SilentlyContinue)) {
            Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force | Out-Null
        }
        Install-Module OSD -Force -SkipPublisherCheck -Scope AllUsers
    }
    Import-Module OSD -Force
    Say "OSD module version: $((Get-Module OSD).Version)"
}

# What the saved boot environment on this PC was built with ($null = none, or built by hand).
function Get-WinPEInfo {
    $marker = "$($Settings.Workspace)\RWW-WinPE.json"
    if (-not (Test-Path "$($Settings.Workspace)\Media\sources\boot.wim") -or -not (Test-Path $marker)) { return $null }
    try { return Get-Content $marker -Raw | ConvertFrom-Json } catch { return $null }
}

# Downloads one boot driver set (Dell, USB, ...) with OSDCloud's own downloader and returns its folder.
# Why not let Edit-OSDCloudWinPE fetch it, as it can? Dell's site regularly turns the lookup away
# ("DriverPack Info Offline"), and OSDCloud then stops the whole build. Here a failed download is
# retried, and a set that was downloaded before is kept and reused when the site is down.
function Get-BootDriverSet {
    param([string]$Set, [int]$ExtraCount)
    $dir   = "$($Settings.WorkRoot)\BootDrivers\$Set"
    $stamp = "$dir\_saved.txt"
    $have  = @(Get-ChildItem $dir -Recurse -Filter '*.inf' -ErrorAction SilentlyContinue).Count
    $fresh = $have -and (Test-Path $stamp) -and (((Get-Date) - (Get-Item $stamp).LastWriteTime).TotalDays -lt $Settings.BootDriverMaxAgeDays)
    if ($fresh -and -not $RebuildWinPE) { Say "  $Set drivers: using the saved copy ($have driver(s))"; return $dir }

    $new = "$dir.new"
    foreach ($wait in 0, 20, 45, 90) {
        if ($wait) { Say "  $Set drivers: trying again in $wait seconds..."; Start-Sleep -Seconds $wait }
        Remove-Item $new -Recurse -Force -ErrorAction SilentlyContinue
        try { do { $null = Save-WinPECloudDriver -CloudDriver $Set -Path $new } while ($false) }
        catch { Warn "$Set drivers: the download did not work ($_)" }
        $got = @(Get-ChildItem $new -Recurse -Filter '*.inf' -ErrorAction SilentlyContinue).Count
        if ($got) {
            Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
            Move-Item $new $dir
            Set-Content $stamp (Get-Date -Format s) -Encoding ASCII
            Say "  $Set drivers: downloaded ($got driver(s))"
            return $dir
        }
    }
    Remove-Item $new -Recurse -Force -ErrorAction SilentlyContinue
    if ($have) { Warn "$Set drivers could not be downloaded right now. Using the copy saved on $((Get-Item $dir).LastWriteTime.ToString('yyyy-MM-dd')) instead."; return $dir }
    if ($ExtraCount) { Warn "$Set drivers could not be downloaded; carrying on with the drivers in $($Settings.ExtraWinPEDrivers) only."; return $null }
    throw "The $Set boot drivers could not be downloaded after 4 tries (the manufacturer's site is turning the request away).`n  Try again in a few minutes. To carry on without the download, put the extracted WinPE driver pack into`n  $($Settings.ExtraWinPEDrivers)"
}

# Downloads a vendor's own WinPE driver pack (the WinPEDriverPack entry of a vendor module) and
# returns @{ File; Path }, or $null if there is none to be had. The saved copy is reused until the
# vendor publishes a pack with a different file name.
function Get-VendorBootPack {
    param($Vendor, [int]$ExtraCount)
    $pack  = $Vendor.WinPEDriverPack
    $dir   = "$($Settings.WorkRoot)\BootDrivers\$($Vendor.Name)-pack"
    $stamp = "$dir\_saved.txt"
    $savedFile = $null
    if ((Test-Path $stamp) -and @(Get-ChildItem $dir -Recurse -Filter '*.inf' -ErrorAction SilentlyContinue).Count) { $savedFile = (Get-Content $stamp -First 1).Trim() }
    if (-not $pack.Signer) { throw "$($Vendor.Name): WinPEDriverPack needs a Signer." }

    $url = $null
    if ($pack.Find) {
        try { $url = [string](& $pack.Find @{ Temp = $Temp } | Select-Object -Last 1) }
        catch { Warn "$($Vendor.Name) boot drivers: could not look up the newest pack ($_)" }
    }
    if ($url -notmatch '^https://\S+\.(cab|zip)$') {
        if ($savedFile) { Say "  $($Vendor.Name) boot drivers: using the saved copy ($savedFile)"; return @{ File = $savedFile; Path = $dir } }
        $url = $pack.LastKnownGood
        if ($url) { Say "  $($Vendor.Name) boot drivers: using the last known good link" }
    }
    $manual = "Download it in a browser and save the file (as it is, not extracted) into`n  $($Settings.ExtraWinPEDrivers)`n  then build again:  $(if ($url) { $url } else { 'the vendor''s WinPE driver pack' })"
    try {
        if (-not $url) { throw 'no download link' }
        $file = Split-Path $url -Leaf
        if ($savedFile -eq $file) { Say "  $($Vendor.Name) boot drivers: $file is still the newest, using the saved copy"; return @{ File = $file; Path = $dir } }

        Say "  $($Vendor.Name) boot drivers: downloading $file"
        $dl = Join-Path $Temp $file
        Invoke-Download $url $dl
        $sig = Get-AuthenticodeSignature -FilePath $dl
        if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch $pack.Signer) { throw "the downloaded pack is not validly signed by '$($pack.Signer)' (status: $($sig.Status))" }
        $new = "$dir.new"
        Expand-DriverPack -File $dl -Destination $new
        $got = @(Get-ChildItem $new -Recurse -Filter '*.inf').Count
        if (-not $got) { throw 'the downloaded pack holds no drivers' }
        Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
        Move-Item $new $dir
        Set-Content $stamp $file -Encoding ASCII
        Say "  $($Vendor.Name) boot drivers: $got driver(s), signature verified"
        return @{ File = $file; Path = $dir }
    }
    catch {
        Remove-Item "$dir.new" -Recurse -Force -ErrorAction SilentlyContinue
        if ($savedFile) { Warn "$($Vendor.Name) boot drivers: $_  Using the saved copy ($savedFile) instead."; return @{ File = $savedFile; Path = $dir } }
        if ($ExtraCount) { Warn "$($Vendor.Name) boot drivers: $_  Carrying on with the drivers in $($Settings.ExtraWinPEDrivers)."; return $null }
        throw "$($Vendor.Name) boot drivers: $_`n  $manual"
    }
}

# Unpacks a driver pack (.cab or .zip). 32-bit drivers are dropped: the boot environment is 64-bit.
function Expand-DriverPack {
    param([string]$File, [string]$Destination)
    Remove-Item $Destination -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $Destination | Out-Null
    if ($File -match '\.zip$') { Expand-Archive -Path $File -DestinationPath $Destination -Force }
    else {
        & "$env:windir\System32\expand.exe" -R $File -F:* $Destination | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "expand.exe could not unpack $(Split-Path $File -Leaf) (code $LASTEXITCODE)" }
    }
    Get-ChildItem $Destination -Recurse -Directory -Filter 'x86' | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
}

function Build-WinPE {
    param([string[]]$CloudDrivers, $Vendors, $WiFiDriver)   # $WiFiDriver: $null, or @{ Version; Path } from Get-IntelWiFiDriver
    $ws     = $Settings.Workspace
    $wim    = "$ws\Media\sources\boot.wim"
    $marker = "$ws\RWW-WinPE.json"
    $extra  = $Settings.ExtraWinPEDrivers
    $extraCount = 0
    if (Test-Path $extra) {
        # A driver pack dropped here as a .cab or .zip (downloaded by hand) is unpacked next to itself.
        foreach ($packed in Get-ChildItem $extra -File | Where-Object { $_.Extension -match '^\.(cab|zip)$' }) {
            $target = Join-Path $extra $packed.BaseName
            if (-not (Test-Path $target)) { Say "Unpacking $($packed.Name) found in $extra"; Expand-DriverPack -File $packed.FullName -Destination $target }
        }
        $extraCount = @(Get-ChildItem $extra -Recurse -Filter '*.inf').Count
    }

    # Vendor driver packs first: which pack is current decides whether the saved boot environment is still good.
    Say 'Boot drivers:'
    $paths = @()
    $packNames = @()
    foreach ($v in @($Vendors | Where-Object { $_.WinPEDriverPack })) {
        $p = Get-VendorBootPack -Vendor $v -ExtraCount $extraCount
        if ($p) { $paths += $p.Path; $packNames += $p.File }
    }
    $wifiNote = $(if ($WiFiDriver) { "WinRE+IntelWiFi-$($WiFiDriver.Version)" } else { 'none' })
    $want = ((@($CloudDrivers) + $packNames | Sort-Object -Unique) -join ',') + "|extra:$extraCount|wifi:$wifiNote"

    $have = Get-WinPEInfo
    if ($have -and -not $RebuildWinPE) {
        if ($have.Drivers -eq $want) { Say "Reusing the saved boot environment in $ws (built $($have.Built))"; return }
        Say "The boot environment's contents changed; rebuilding it."
        Say "  was:  $($have.Drivers)"
        Say "  now:  $want"
    }
    elseif ((Test-Path $wim) -and -not $have) { Say "The boot environment in $ws was not finished by this tool; rebuilding it." }

    $free = [math]::Round((Get-PSDrive C).Free / 1GB, 1)
    if ($free -lt 12) { throw "Only $free GB free on C:. Building the boot environment needs about 12 GB." }
    Install-BuildTools

    # Get every driver set BEFORE touching the workspace, so a download problem stops here cleanly.
    foreach ($set in ($CloudDrivers | Sort-Object -Unique)) { $p = Get-BootDriverSet -Set $set -ExtraCount $extraCount; if ($p) { $paths += $p } }

    # The marker is only written at the very end, so a build that is cancelled or fails is rebuilt next time.
    Remove-Item $marker -Force -ErrorAction SilentlyContinue
    # A cancelled build can leave boot.wim mounted, which blocks the next build.
    foreach ($m in @(Get-WindowsImage -Mounted -ErrorAction SilentlyContinue | Where-Object { $_.ImagePath -like "$ws\*" })) {
        Say "Releasing a boot image left mounted by an earlier run ($($m.Path))..."
        try { Dismount-WindowsImage -Path $m.Path -Discard -ErrorAction Stop | Out-Null } catch { Warn "Could not release it: $_" }
    }

    # OSDCloud bakes anything under <workspace>\Config into the boot image, where it would run a second time.
    $stray = @(Get-ChildItem "$ws\Config\Scripts" -Recurse -Filter '*.ps1' -ErrorAction SilentlyContinue)
    if ($stray) { Warn "Scripts found in $ws\Config\Scripts will be baked into the boot image and run twice. Remove them: $($stray.Name -join ', ')" }

    # OSD's commands sometimes stop with a bare "break", which would end this script too.
    # Wrapping each call in a one-time loop keeps a stray break inside the loop.
    #
    # The template is the untouched starting image. OSDCloud has a "default" one (plain WinPE from
    # the ADK) and named ones; New-OSDCloudWorkspace copies whichever was selected last.
    if ($WiFiDriver) {
        $tplName = $Settings.WiFiTemplate
        if (-not (Test-Path "$env:ProgramData\OSDCloud\Templates\$tplName\Media\sources\boot.wim")) {
            Say 'Building the Wi-Fi capable template from this PC''s Windows Recovery Environment (about 10 minutes)...'
            do { New-OSDCloudTemplate -Name $tplName -WinRE } while ($false)
            if (-not (Test-Path "$env:ProgramData\OSDCloud\Templates\$tplName\Media\sources\boot.wim")) {
                throw "The Wi-Fi template could not be built. It needs this PC's Windows Recovery Environment: run 'reagentc /info' and, if it says Disabled, 'reagentc /enable'. Or build without the Wi-Fi option."
            }
        }
        do { $null = Set-OSDCloudTemplate -Name $tplName } while ($false)
    }
    else {
        if (-not (Test-Path "$env:ProgramData\OSDCloud\Media\sources\boot.wim")) {
            Say 'Building the WinPE template (about 5 minutes)...'
            do { New-OSDCloudTemplate } while ($false)
        }
        do { $null = Set-OSDCloudTemplate -Name default } while ($false)
    }
    Say 'Creating the workspace...'
    do { New-OSDCloudWorkspace -WorkspacePath $ws } while ($false)
    if (-not (Test-Path $wim)) { throw "The OSDCloud workspace was not created ($wim is missing). SentinelOne or another security tool may have blocked DISM." }

    Say "Adding drivers ($((@($CloudDrivers) + $packNames) -join ', ')) and the OSDCloud start-up (about 5 minutes)..."
    $edit = @{ WorkspacePath = $ws; StartOSDCloudGUI = $true }
    if ($extraCount) { $paths += $extra; Say "  plus $extraCount extra driver(s) from $extra" }
    if ($WiFiDriver) { $paths += $WiFiDriver.Path; Say "  plus the Intel Wi-Fi driver $($WiFiDriver.Version)" }
    if ($paths) { $edit.DriverPath = $paths }
    $before = (Get-Item $wim).LastWriteTime
    do { Edit-OSDCloudWinPE @edit } while ($false)
    if ((Get-Item $wim).LastWriteTime -le $before) { throw 'Edit-OSDCloudWinPE did not update boot.wim. Scroll up for its error.' }

    # The USB's boot partition is 2 GB (FAT32).
    $mediaGB = [math]::Round(((Get-ChildItem "$ws\Media" -Recurse -File | Measure-Object Length -Sum).Sum / 1GB), 2)
    if ($mediaGB -gt 1.9) { throw "The boot files are $mediaGB GB, too large for the USB's 2 GB boot partition. Remove extra drivers from $extra, or build without Wi-Fi." }

    @{ Drivers = $want; Built = (Get-Date -Format 'yyyy-MM-dd HH:mm'); OSDModule = [string](Get-Module OSD).Version; WiFi = [bool]$WiFiDriver } |
        ConvertTo-Json | Set-Content $marker -Encoding ASCII
    Say "Boot environment ready ($mediaGB GB)."
}

# ---- 3b. Intel Wi-Fi driver (only with -WiFi) --------------------------------
# Reads Intel's download page and returns @{ Version; Url; Sha512 } for the current driver zip,
# or $null if the page no longer looks the way this expects. Kept separate so it is easy to fix:
# save the page from a browser and run   Find-IntelWiFiLink (Get-Content page.html -Raw)
function Find-IntelWiFiLink {
    param([string]$Html)
    $text = $Html -replace '\\u002[Ff]', '/' -replace '\\/', '/' -replace '&#x2[Ff];', '/' -replace '%2[Ff]', '/'
    $file = [regex]::Match($text, 'WiFi-(\d+(?:\.\d+){1,3})-Driver64-Win10-Win11\.zip')
    if (-not $file.Success) { return $null }
    $version = $file.Groups[1].Value
    # Best case: the full link is on the page. Otherwise build it from Intel's folder number,
    # which the page also uses for the release notes of the same driver.
    $full = [regex]::Match($text, "https://downloadmirror\.intel\.com/\d+/$([regex]::Escape($file.Value))")
    if ($full.Success) { $url = $full.Value }
    else {
        $ids = [regex]::Matches($text, 'downloadmirror\.intel\.com/(\d+)/') | ForEach-Object { $_.Groups[1].Value }
        $id = $ids | Group-Object | Sort-Object Count -Descending | Select-Object -First 1
        if (-not $id) { return $null }
        $url = "https://downloadmirror.intel.com/$($id.Name)/$($file.Value)"
    }
    $hashes = @([regex]::Matches($text, '(?<![0-9A-Fa-f])[0-9A-Fa-f]{128}(?![0-9A-Fa-f])') | ForEach-Object { $_.Value.ToUpper() } | Sort-Object -Unique)
    return @{ Version = $version; Url = $url; Sha512 = $hashes }
}

# Returns @{ Version; Path } of an extracted, verified Intel Wi-Fi driver, downloading it when
# Intel has published a newer one than the saved copy.
function Get-IntelWiFiDriver {
    $root = "$($Settings.WorkRoot)\IntelWiFi"
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    Get-ChildItem $root -Directory -Filter '_new*' | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    $saved = Get-ChildItem $root -Directory | Where-Object { $_.Name -match '^\d+(\.\d+)+$' } | Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
    $manual = "Download 'Intel Wireless Wi-Fi Drivers for IT Administrators' (the .zip) in a browser, extract it into`n  $($Settings.ExtraWinPEDrivers)`n  and run the builder again."

    try {
        Invoke-Download $Settings.IntelWiFiPage "$Temp\intel-wifi.html"
        $link = Find-IntelWiFiLink (Get-Content "$Temp\intel-wifi.html" -Raw)
        if (-not $link) { throw "Intel's download page no longer lists a 'WiFi-<version>-Driver64-Win10-Win11.zip' link (see IntelWiFiPage in the settings)." }
        if ($saved -and ([version]$saved.Name -ge [version]$link.Version)) {
            Say "  Intel Wi-Fi driver $($saved.Name): already the current version, using the saved copy"
            return @{ Version = $saved.Name; Path = $saved.FullName }
        }

        Say "  Intel Wi-Fi driver $($link.Version): downloading from $($link.Url)"
        $zip = "$Temp\intel-wifi.zip"
        Invoke-Download $link.Url $zip
        if ($link.Sha512) {
            $hash = (Get-FileHash $zip -Algorithm SHA512).Hash
            if ($link.Sha512 -notcontains $hash) { throw 'The downloaded file does not match the SHA512 fingerprint on Intel''s page.' }
            Say '  Fingerprint matches the one on Intel''s page.'
        }
        $new = "$root\_new"
        Expand-Archive -Path $zip -DestinationPath $new -Force
        # Every driver in the pack comes with a signed catalog (.cat). All of them must check out.
        $cats = @(Get-ChildItem $new -Recurse -Filter '*.cat')
        $infs = @(Get-ChildItem $new -Recurse -Filter '*.inf')
        if (-not $cats -or -not $infs) { throw 'The downloaded zip holds no drivers.' }
        foreach ($cat in $cats) {
            $sig = Get-AuthenticodeSignature -FilePath $cat.FullName
            if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Microsoft|Intel') { throw "Driver catalog $($cat.Name) is not validly signed by Microsoft or Intel (status: $($sig.Status))." }
        }
        Move-Item $new "$root\$($link.Version)"
        Get-ChildItem $root -Directory | Where-Object { $_.Name -ne $link.Version } | Remove-Item -Recurse -Force
        Say "  $($infs.Count) driver(s), $($cats.Count) signed catalog(s) verified."
        return @{ Version = $link.Version; Path = "$root\$($link.Version)" }
    }
    catch {
        Remove-Item "$root\_new" -Recurse -Force -ErrorAction SilentlyContinue
        if ($saved) { Warn "Could not get the current Intel Wi-Fi driver ($_). Using the saved $($saved.Name) instead."; return @{ Version = $saved.Name; Path = $saved.FullName } }
        throw "Intel Wi-Fi driver: $_`n  To carry on without the automatic download: $manual"
    }
}

# ---- 4. Vendor installers -----------------------------------------------------
# Returns $null when the file is good, otherwise the reason it is not.
function Test-VendorFile {
    param($File, [string]$Path)
    $sig = Get-AuthenticodeSignature -FilePath $Path
    if ($sig.Status -ne 'Valid') { return "its digital signature is '$($sig.Status)'" }
    if ($File.Signer -and $sig.SignerCertificate.Subject -notmatch $File.Signer) { return "it is signed by '$($sig.SignerCertificate.Subject)', expected '$($File.Signer)'" }
    if ($File.Sha256) {
        $hash = (Get-FileHash -Path $Path -Algorithm SHA256).Hash
        if ($hash -ne $File.Sha256.ToUpper()) { return "its SHA256 is $hash, expected $($File.Sha256.ToUpper())" }
    }
    return $null
}

function Get-VendorFiles {
    param($Vendor)
    $dir = Join-Path "$($Settings.WorkRoot)\Cache" $Vendor.Name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $names = @()
    foreach ($file in @($Vendor.Files)) {
        if (-not $file.Signer) { throw "$($Vendor.Name): '$($file.Name)' needs a Signer." }
        $names += $file.FileName
        $path = Join-Path $dir $file.FileName
        $cached = (Test-Path $path) -and -not (Test-VendorFile $file $path)
        $stale  = $cached -and $file.MaxAgeDays -and (((Get-Date) - (Get-Item $path).LastWriteTime).TotalDays -gt $file.MaxAgeDays)
        if ($cached -and -not $stale) { Say "  $($file.Name): using the saved copy"; continue }

        Say "  $($file.Name): downloading..."
        $new = Join-Path $dir ('_new_' + $file.FileName)       # keeps the .exe ending, which the signature check needs
        try {
            Invoke-Download $file.Url $new
            $problem = Test-VendorFile $file $new
            if ($problem) { throw "The downloaded file was rejected: $problem" }
            Move-Item -Path $new -Destination $path -Force
        }
        catch {
            Remove-Item $new -Force -ErrorAction SilentlyContinue
            if ($cached) { Warn "$($file.Name): $_  Using the older saved copy instead."; continue }
            throw "$($Vendor.Name) - $($file.Name): $_`n  If the site blocks this PC, download the file in a browser and save it as:`n  $path"
        }
    }
    # Drop files a newer vendor module no longer lists (an old Dell Command Update, for example).
    Get-ChildItem $dir -File | Where-Object { $names -notcontains $_.Name } | Remove-Item -Force
}

# ---- 4b. Apps Deploy menu launcher ------------------------------------------
# Saved in Cache\AppsDeploy, which the copy step mirrors to the USB like a vendor's installers.
# Stage 4 of the deployment puts it on the Administrator's desktop.
function Get-AppsDeployLauncher {
    $dir  = "$($Settings.WorkRoot)\Cache\AppsDeploy"
    $path = "$dir\AppsDeploy.bat"
    if ($NoAppsDeploy) { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue; Say '  Apps Deploy menu: left off this USB, as chosen.'; return }
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    try {
        Invoke-Download $Settings.AppsDeployUrl "$Temp\AppsDeploy.bat"
        # A sign-in page or an error page saved as .bat must never reach a desktop.
        $text = Get-Content "$Temp\AppsDeploy.bat" -Raw
        if ($text -notmatch '(?i)^\s*@echo off' -or $text -notmatch 'rww-installers') { throw 'the downloaded file is not the Apps Deploy launcher' }
        Copy-Item "$Temp\AppsDeploy.bat" $path -Force
        Say '  Apps Deploy menu: downloaded the current launcher'
    }
    catch {
        if (Test-Path $path) { Warn "Apps Deploy menu: $_  Using the saved launcher instead." }
        else { throw "Apps Deploy menu launcher: $_`n  Check access to raw.githubusercontent.com, or untick the Apps Deploy menu." }
    }
}

# ---- 5/6. Copy everything onto the USB ---------------------------------------
function Copy-ToUsb {
    param($Usb, [string]$PackageRoot, $Vendors, $Skipped)      # $Vendors: update tools to include; $Skipped: to leave off
    $boot = "$($Usb.BootLetter):\"
    $osd  = "$($Usb.DataLetter):\OSDCloud"

    Say 'Copying the boot files...'
    Invoke-Robocopy "$($Settings.Workspace)\Media" $boot @('/E', '/FFT')

    Say 'Copying the scripts...'
    # /MIR also deletes what is no longer in the package (older script versions would otherwise still run).
    Invoke-Robocopy "$PackageRoot\Payload\Config\Scripts" "$osd\Config\Scripts" @('/MIR')
    Invoke-Robocopy "$PackageRoot\Payload\Automate" "$osd\Automate" @('/MIR')
    # A vendor module that is not on the USB simply does not run, so leaving a tool off = removing its file.
    foreach ($v in $Skipped) { Remove-Item "$osd\Config\Scripts\SetupComplete\Vendors\$($v.ModuleFile)" -Force }

    Say 'Copying the installers...'
    $cache = "$($Settings.WorkRoot)\Cache"
    Get-ChildItem $cache -Directory | Where-Object { $_.Name -ne 'AppsDeploy' -and @($Vendors.Name) -notcontains $_.Name } | Remove-Item -Recurse -Force
    # /MIR also removes what is no longer wanted, e.g. the Automate agent that USBs built before v2.7 carried.
    $oldAgent = Test-Path "$osd\Config\Installers\Automate"
    Invoke-Robocopy $cache "$osd\Config\Installers" @('/MIR')
    if ($oldAgent) { Say 'Removed the Automate agent this USB used to carry (it is installed with the Apps Deploy menu now).' }

    # Apps Deploy launcher, a second time: in its own folder at the top of the USB for techs to run by hand.
    $appsDir = "$($Usb.DataLetter):\$($Settings.AppsFolder)"
    if (Test-Path "$cache\AppsDeploy\AppsDeploy.bat") {
        New-Item -ItemType Directory -Force -Path $appsDir | Out-Null
        Copy-Item "$cache\AppsDeploy\AppsDeploy.bat" -Destination $appsDir -Force
        Unblock-File "$appsDir\AppsDeploy.bat"
    }
    else {
        Remove-Item "$appsDir\AppsDeploy.bat" -Force -ErrorAction SilentlyContinue
        if ((Test-Path $appsDir) -and -not (Get-ChildItem $appsDir -Force)) { Remove-Item $appsDir -Force }   # leave it if a tech keeps other files there
    }

    # Clear the "downloaded from the internet" flag, which makes silent installs hang.
    Get-ChildItem "$osd\Config", "$osd\Automate" -Recurse -File | Unblock-File
}

# ---- 7. Check the result ------------------------------------------------------
function Test-Usb {
    param($Usb, $Vendors)
    $osd = "$($Usb.DataLetter):\OSDCloud"
    $problems = @()
    $need = @(
        "$($Usb.BootLetter):\sources\boot.wim", "$($Usb.BootLetter):\EFI\Boot\bootx64.efi",
        "$osd\Automate\Start-OSDCloudGUI.json", "$osd\Config\Scripts\SetupComplete\SetupComplete.cmd"
    )
    foreach ($f in $need) { if (-not (Test-Path $f)) { $problems += "missing: $f" } }
    if ((Test-Path $need[0]) -and (Get-Item $need[0]).Length -ne (Get-Item "$($Settings.Workspace)\Media\sources\boot.wim").Length) { $problems += 'boot.wim on the USB differs from the one on this PC' }
    foreach ($s in Get-ChildItem "$osd\Config\Scripts" -Recurse -Filter '*.ps1') {
        $tokens = $null; $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($s.FullName, [ref]$tokens, [ref]$errs)
        if ($errs) { $problems += "$($s.Name): $(@($errs).Count) syntax error(s)" }
    }
    foreach ($folder in 'Startup', 'Shutdown') {
        $n = @(Get-ChildItem "$osd\Config\Scripts\$folder" -Recurse -Filter '*.ps1').Count
        if ($n -ne 1) { $problems += "$folder holds $n scripts (must be exactly 1: OSDCloud runs them all)" }
    }
    if (-not $NoAppsDeploy) {
        foreach ($f in "$osd\Config\Installers\AppsDeploy\AppsDeploy.bat", "$($Usb.DataLetter):\$($Settings.AppsFolder)\AppsDeploy.bat") { if (-not (Test-Path $f)) { $problems += "missing: $f" } }
    }
    foreach ($v in $Vendors) { foreach ($f in @($v.Files)) { if (-not (Test-Path "$osd\Config\Installers\$($v.Name)\$($f.FileName)")) { $problems += "missing installer: $($v.Name)\$($f.FileName)" } } }
    return $problems
}

# ---- 8. Eject ----------------------------------------------------------------
# The same thing as "Safely Remove Hardware" in the system tray: Windows is asked to eject the USB
# device the disk belongs to. Returns $true when the drive is gone and safe to pull.
function Dismount-Usb {
    param([int]$Number)
    if (-not ('RwwEject' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class RwwEject {
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)] static extern int CM_Locate_DevNodeW(out uint devInst, string deviceId, uint flags);
    [DllImport("cfgmgr32.dll")] static extern int CM_Get_Parent(out uint parent, uint devInst, uint flags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)] static extern int CM_Request_Device_EjectW(uint devInst, out int vetoType, StringBuilder vetoName, uint nameLength, uint flags);
    // "" = ejected; otherwise the reason it was not.
    public static string Eject(string diskDeviceId) {
        uint disk, usb; int veto;
        if (CM_Locate_DevNodeW(out disk, diskDeviceId, 0) != 0) return "the disk was not found";
        if (CM_Get_Parent(out usb, disk, 0) != 0) return "the disk's USB device was not found";
        StringBuilder who = new StringBuilder(260);
        int rc = CM_Request_Device_EjectW(usb, out veto, who, 260, 0);
        if (rc == 0 && veto == 0) return "";
        return "Windows refused (code " + rc + ", veto " + veto + (who.Length > 0 ? ", held by " + who : "") + ")";
    }
}
'@
    }
    $id = (Get-CimInstance Win32_DiskDrive -Filter "Index=$Number").PNPDeviceID
    if (-not $id) { Warn "Eject: disk $Number was not found."; return $false }
    # Make sure everything is written before letting go.
    foreach ($letter in @(Get-Partition -DiskNumber $Number -ErrorAction SilentlyContinue | Where-Object DriveLetter | ForEach-Object { $_.DriveLetter })) {
        try { Write-VolumeCache -DriveLetter $letter -ErrorAction Stop } catch { }
    }
    $why = ''
    foreach ($try in 1..5) {                              # antivirus or Explorer can hold the drive for a few seconds
        $why = [RwwEject]::Eject($id)
        if (-not $why) { return $true }
        Start-Sleep -Seconds 3
    }
    Warn "The USB could not be ejected: $why. Eject it from the system tray before unplugging it."
    return $false
}

if ($DefinitionsOnly) { return }

# ================================== MAIN ======================================
$identity = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { Write-Host 'FAILED: run this as administrator (use Build-OSDCloudUSB.bat).' -ForegroundColor Red; exit 1 }

$Temp = Join-Path $env:TEMP ("RWW-OSDCloudUSB\work-" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Force -Path $Temp, "$($Settings.WorkRoot)\Logs", "$($Settings.WorkRoot)\Cache" | Out-Null
$logFile = "$($Settings.WorkRoot)\Logs\Build-$(Get-Date -Format 'yyyyMMdd-HHmmss').log"
if (-not $NoTranscript) { Start-Transcript -Path $logFile | Out-Null }
$exitCode = 0
$SkipVendor = @($SkipVendor | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })   # "-File" passes A,B as one text

try {
    Write-Host "RANDYS OSDCloud USB builder v$Version" -ForegroundColor Green
    if ($DiskNumber -lt 0 -or -not $Mode) { throw 'Nothing to do: -DiskNumber and -Mode are required. Start Build-OSDCloudUSB.bat for the window.' }

    Step 'Package and USB drive'
    $package = $PSScriptRoot
    if (-not (Test-Path "$package\Payload\Config\Scripts")) { throw "The Payload folder is missing next to this script ($package)." }
    $allVendors = @(Get-VendorModules $package)
    $unknown = @($SkipVendor | Where-Object { @($allVendors.Name) -notcontains $_ })
    if ($unknown) { throw "-SkipVendor names no vendor module: $($unknown -join ', '). Modules: $(@($allVendors.Name) -join ', ')" }
    $vendors = @($allVendors | Where-Object { $SkipVendor -notcontains $_.Name })
    $skipped = @($allVendors | Where-Object { $SkipVendor -contains $_.Name })
    Say "Vendor update tools on this USB: $(if ($vendors) { @($vendors.Name) -join ', ' } else { 'none' })"

    # Boot drivers come from every module, ticked or not: the USB must still start on that brand's hardware.
    $drivers = @(@(@($Settings.WinPECloudDrivers) + @($allVendors | ForEach-Object { $_.WinPECloudDrivers })) | Where-Object { $_ } | Sort-Object -Unique)
    $bad = @($drivers | Where-Object { $ValidCloudDrivers -notcontains $_ })
    if ($bad) { throw "Unknown WinPE driver set(s): $($bad -join ', '). Valid: $($ValidCloudDrivers -join ', ')" }

    $usb = Get-UsbDisks | Where-Object { $_.Number -eq $DiskNumber }
    $why = Test-UsbDisk $usb
    if ($why) { throw "Disk $DiskNumber cannot be used: $why." }
    if ($ExpectDisk -and $usb.Fingerprint -ne $ExpectDisk) { throw "Disk $DiskNumber is not the drive that was chosen (drives were plugged in or removed since). Nothing was changed; choose the drive again." }
    if ($Mode -eq 'Update' -and -not $usb.IsDeployUsb) { throw "Disk $DiskNumber is not a deployment USB yet, so it cannot be updated. Use Wipe." }
    Say ("Disk {0}: {1}, {2} GB [{3}] - {4}" -f $usb.Number, $usb.Name, $usb.SizeGB, $usb.Volumes, $(if ($Mode -eq 'Wipe') { 'will be ERASED and built from scratch' } else { 'will be updated' }))

    $wifiDriver = $null
    if ($WiFi) {
        Step 'Wi-Fi driver'
        $wifiDriver = Get-IntelWiFiDriver
    }

    Step 'Boot environment'
    Build-WinPE -CloudDrivers $drivers -Vendors $allVendors -WiFiDriver $wifiDriver

    Step 'Installers'
    foreach ($v in $vendors) { Get-VendorFiles $v }
    Get-AppsDeployLauncher

    Step "USB (disk $($usb.Number))"
    if ($Mode -eq 'Wipe') {
        Say 'Erasing and partitioning...'
        $usb = Initialize-Usb -Number $usb.Number
    }
    elseif (-not ($usb.DataLetter -and $usb.BootLetter)) { throw 'Both partitions of the USB need a drive letter. Unplug it, plug it back in and try again, or choose Wipe.' }
    Copy-ToUsb -Usb $usb -PackageRoot $package -Vendors $vendors -Skipped $skipped

    Step 'Check'
    $problems = @(Test-Usb -Usb $usb -Vendors $vendors)
    # The build record. "Built" is the date of the last build OR update: the window, the deployment
    # dialog and the note file below all show it, so a stale USB is easy to spot.
    $now = Get-Date
    @{
        Version = $Version; Built = $now.ToString('yyyy-MM-dd HH:mm'); BuiltBy = $env:USERNAME; BuiltOn = $env:COMPUTERNAME; LastAction = $Mode
        Vendors = @($vendors | ForEach-Object { $_.Name }); WiFi = [bool]$wifiDriver; AppsDeploy = (-not $NoAppsDeploy)
        UpdateAfterDays = $Settings.UpdateAfterDays
    } | ConvertTo-Json | Set-Content "$($usb.DataLetter):\OSDCloud\RWW-USB.json" -Encoding ASCII

    # The same thing for human eyes: a file at the top of the USB whose NAME carries the date,
    # so File Explorer shows it without opening anything.
    Get-ChildItem "$($usb.DataLetter):\" -Filter 'USB last updated *.txt' -File -ErrorAction SilentlyContinue | Remove-Item -Force
    @(
        "RANDYS OSDCloud deployment USB"
        ""
        "Last updated:      $($now.ToString('yyyy-MM-dd HH:mm')) by $env:USERNAME on $env:COMPUTERNAME ($(if ($Mode -eq 'Wipe') { 'built from scratch' } else { 'updated' }))"
        "Builder version:   $Version"
        "Update again by:   $($now.AddDays($Settings.UpdateAfterDays).ToString('yyyy-MM-dd')) (every $($Settings.UpdateAfterDays) days)"
        ""
        "Update tools:      $(if ($vendors) { @($vendors.Name) -join ', ' } else { 'none' })"
        "Apps Deploy menu:  $(if ($NoAppsDeploy) { 'not included' } else { "included - also in the '$($Settings.AppsFolder)' folder on this drive" })"
        "Wi-Fi boot:        $(if ($wifiDriver) { "yes (Intel driver $($wifiDriver.Version))" } else { 'no - wired Ethernet only' })"
        ""
        "To update: run Build-OSDCloudUSB.bat on a tech PC, pick this drive, choose 'Update it'."
    ) | Set-Content "$($usb.DataLetter):\USB last updated $($now.ToString('yyyy-MM-dd')).txt" -Encoding ASCII

    if ($problems) {
        $exitCode = 2
        Write-Host 'PROBLEM: the USB was built, but the check found:' -ForegroundColor Red
        $problems | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
    }
    else {
        Write-Host "Done. Disk $($usb.Number) is a RANDYS deployment USB." -ForegroundColor Green
        Say "  Update tools: $(if ($vendors) { @($vendors.Name) -join ', ' } else { 'none' })   |   Apps Deploy menu: $(if ($NoAppsDeploy) { 'no' } else { 'yes' })   |   Wi-Fi boot: $(if ($wifiDriver) { "yes (Intel $($wifiDriver.Version))" } else { 'no' })"
        Say "  Dated today; update it again by $($now.AddDays($Settings.UpdateAfterDays).ToString('yyyy-MM-dd'))."
    }
}
catch {
    $exitCode = 1
    Write-Host ''
    Write-Host "FAILED: $_" -ForegroundColor Red
    Write-Host 'Stopped here. Fix the cause and build again; it is safe to repeat.' -ForegroundColor Red
}
finally {
    Set-Location $env:SystemRoot
    Remove-Item $Temp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($exitCode -eq 0) {
    if ($Eject) {
        Step 'Eject'
        if (Dismount-Usb -Number $DiskNumber) { Write-Host 'Ejected. The USB can be unplugged now.' -ForegroundColor Green }
    }
    else { Say '  Eject it from the system tray before unplugging it.' }
    Say '  Boot the new computer from it (F12 on a Dell).'
}

if ($Cleanup -and $exitCode -eq 0) {
    Step 'Clean up this PC'
    Remove-Item $Settings.Workspace, "$env:ProgramData\OSDCloud", "$($Settings.WorkRoot)\Cache", "$($Settings.WorkRoot)\IntelWiFi", "$($Settings.WorkRoot)\BootDrivers" -Recurse -Force -ErrorAction SilentlyContinue
    Say 'Removed the saved boot environment and downloads. The next build on this PC takes 20-40 minutes again.'
    Say '(The Windows ADK and the OSD module stay installed; remove them from Settings > Apps if wanted.)'
}
if (-not $NoTranscript) { Stop-Transcript | Out-Null }
exit $exitCode
