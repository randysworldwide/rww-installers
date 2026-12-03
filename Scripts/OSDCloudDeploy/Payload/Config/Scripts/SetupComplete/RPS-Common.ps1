<#
Shared functions for stage 3 (Install-RPSBaseline.ps1) and stage 4 (Install-RPSPostLogon.ps1).
Both scripts load this file first; vendor modules (Vendors\*.ps1) can use everything in here.

Everything the deployment leaves on the machine lives under C:\ProgramData\RWW\OSDCloud:
    deploy.json    choices made in the WinPE dialog (no password)
    Installers\    copied from the USB, deleted when the deployment finishes
    Scripts\       copy of this folder, used by the post-logon task
    Logs\          1-WinPE.log, 2-FirstBoot.log, 3-PostLogon.log and installer logs
#>

$RPSRoot = 'C:\ProgramData\RWW\OSDCloud'
$RPSLogs = "$RPSRoot\Logs"
New-Item -ItemType Directory -Force -Path $RPSLogs | Out-Null

function Write-Step {
    param([string]$Message)
    Write-Host "$(Get-Date -Format s) $Message"
}

# Runs an installer and waits for it, but never forever: after -TimeoutMin it is killed.
# Returns the exit code, -1 on timeout, -2 if it could not start.
# (UseShellExecute = $false matters: it stops Windows showing an invisible
#  "Open File - Security Warning" prompt, which once hung a deployment for hours.)
function Invoke-Install {
    param([string]$Name, [string]$FilePath, [string]$ArgList, [int]$TimeoutMin = 10)
    Write-Step "Running $Name (timeout $TimeoutMin min)"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $ArgList
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    try { $p = [System.Diagnostics.Process]::Start($psi) }
    catch { Write-Warning "Could not start ${Name}: $_"; return -2 }
    if ($p.WaitForExit($TimeoutMin * 60000)) {
        Write-Step "$Name exit code: $($p.ExitCode)"
        return $p.ExitCode
    }
    Write-Warning "$(Get-Date -Format s) $Name TIMED OUT - killing it"
    & taskkill.exe /PID $p.Id /T /F | Out-Null
    return -1
}

# Installs pending Windows Update items of one type ('Driver' or 'Software').
# Feature upgrades, previews and anything that needs user input are skipped.
# Returns an object with Count / Result / Titles, or $null on timeout.
function Install-WUUpdates {
    param([string]$Type = 'Driver', [int]$TimeoutMin = 20)
    $job = Start-Job -ArgumentList $Type -ScriptBlock {
        param($Type)
        try {
            $skip = if ($Type -eq 'Software') { 'Preview|Feature update|Upgrade' } else { 'Preview' }
            $session = New-Object -ComObject Microsoft.Update.Session
            $found = $session.CreateUpdateSearcher().Search("IsInstalled=0 and IsHidden=0 and Type='$Type'")
            $coll = New-Object -ComObject Microsoft.Update.UpdateColl
            foreach ($item in $found.Updates) {
                if ($item.Title -match $skip) { continue }
                $cats = (@(foreach ($c in $item.Categories) { $c.Name }) -join ';')
                if ($cats -match 'Upgrades') { continue }
                if ($item.InstallationBehavior.CanRequestUserInput) { continue }
                if (-not $item.EulaAccepted) { $item.EulaAccepted = $true }
                [void]$coll.Add($item)
            }
            $titles = @(foreach ($item in $coll) { $item.Title })
            if ($coll.Count -eq 0) { return [pscustomobject]@{ Count = 0; Result = $null; Titles = @() } }
            $dl = $session.CreateUpdateDownloader(); $dl.Updates = $coll; [void]$dl.Download()
            $ins = $session.CreateUpdateInstaller(); $ins.ForceQuiet = $true; $ins.Updates = $coll
            $r = $ins.Install()
            [pscustomobject]@{ Count = $coll.Count; Result = $r.ResultCode; Titles = $titles }
        } catch { [pscustomobject]@{ Count = -1; Result = "$_"; Titles = @() } }
    }
    if (Wait-Job $job -Timeout ($TimeoutMin * 60)) {
        $out = Receive-Job $job
        Remove-Job $job -Force
        return $out
    }
    Write-Warning "Windows Update $Type pass TIMED OUT after $TimeoutMin min"
    Stop-Job $job; Remove-Job $job -Force
    return $null
}

# The choices made in the WinPE dialog (stage 1), saved by stage 2.
function Get-RPSDeployInfo {
    $file = "$RPSRoot\deploy.json"
    if (Test-Path $file) {
        try { return (Get-Content $file -Raw | ConvertFrom-Json) } catch { Write-Warning "Could not read ${file}: $_" }
    }
    return [pscustomobject]@{ ComputerName = $null; TimeZone = $null }
}

# The installers folder: the copy on C: if stage 2 made one, otherwise the USB.
function Find-RPSInstallers {
    $candidates = @("$RPSRoot\Installers") +
        @(Get-Volume | Where-Object DriveLetter | ForEach-Object { "$($_.DriveLetter):\OSDCloud\Config\Installers" })
    return ($candidates | Where-Object { Test-Path $_ } | Select-Object -First 1)
}

# Loads the vendor module that matches this computer's manufacturer, or $null.
# A vendor module is a .ps1 in the Vendors folder that returns one hashtable
# (see Vendors\_Template.ps1). Files starting with "_" are ignored.
function Get-RPSVendor {
    param([string]$VendorDir)
    $maker = (Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).Manufacturer
    Write-Step "Manufacturer: $maker"
    if (-not (Test-Path $VendorDir)) { return $null }
    foreach ($file in Get-ChildItem $VendorDir -Filter '*.ps1' | Where-Object { $_.Name -notlike '_*' } | Sort-Object Name) {
        try { $vendor = & $file.FullName } catch { Write-Warning "Vendor module $($file.Name) failed to load: $_"; continue }
        if ($vendor -is [hashtable] -and $vendor.Match -and $maker -match $vendor.Match) {
            Write-Step "Vendor module: $($vendor.Name) ($($file.Name))"
            return $vendor
        }
    }
    Write-Step 'No vendor module matches this manufacturer (Windows Update still installs drivers)'
    return $null
}

# Reconnects the Wi-Fi network the deployment used in WinPE (saved by stage 2).
# Does nothing on a wired deployment. The saved file holds the Wi-Fi password in plain
# text, so it is deleted here whatever happens; Windows keeps its own protected copy.
function Restore-RPSWiFi {
    $dir = "$RPSRoot\WiFi"
    $files = @(Get-ChildItem $dir -Filter '*.xml' -ErrorAction SilentlyContinue)
    if (-not $files) { return }
    try {
        Write-Step "Wi-Fi: restoring $($files.Count) saved connection(s)"
        Start-Service -Name 'WlanSvc' -ErrorAction SilentlyContinue
        # The Wi-Fi adapter can take a moment to appear on a first boot.
        for ($i = 0; $i -lt 12; $i++) {
            if ((& netsh.exe wlan show interfaces 2>&1 | Out-String) -match 'GUID') { break }
            Start-Sleep -Seconds 5
        }
        foreach ($f in $files) {
            $ssid = $null
            try { $ssid = ([xml](Get-Content $f.FullName -Raw)).WLANProfile.name } catch { }
            $out = (& netsh.exe wlan add profile filename="$($f.FullName)" user=all 2>&1 | Out-String).Trim()
            Write-Host "  $ssid : $out"
            if ($ssid) { & netsh.exe wlan connect name="$ssid" 2>&1 | Out-Null }
        }
        # Wait (up to 2 minutes) until the internet answers, so the steps after this have a network.
        for ($i = 0; $i -lt 24; $i++) {
            try { [void][System.Net.Dns]::GetHostAddresses('www.msftconnecttest.com'); Write-Host '  Network is up.'; return } catch { Start-Sleep -Seconds 5 }
        }
        Write-Warning 'Wi-Fi: no network after 2 minutes. Is the Wi-Fi driver installed? Updates will fail until there is a network.'
    }
    finally { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue }
}
