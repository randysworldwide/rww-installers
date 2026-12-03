<#
STAGE 3 of 4 - first boot of the new Windows, as SYSTEM, before anyone signs in.
Started by SetupComplete.cmd. OSDCloud's own Windows Update steps have already run.

  0. Wi-Fi deployments only: reconnects the Wi-Fi network that was used in WinPE.
  1. Vendor setup - installs the manufacturer's update tool (Dell: Dell Command Update).
  2. Windows Update - drivers, then security updates, that appeared after step 1.
  3. Registers a task that runs stage 4 (Install-RPSPostLogon.ps1) after sign-in.
     Vendor updates cannot run here: Dell Command Update refuses to apply updates
     until Windows setup has completely finished.

Apps are NOT installed here, the ConnectWise Automate agent included: the tech installs them
afterwards with the Apps Deploy menu (AppsDeploy.bat on the Administrator's desktop), which
also lets them pick the Automate site.

Every installer has a timeout, so one bad installer cannot stall the deployment.
Log: C:\ProgramData\RWW\OSDCloud\Logs\2-FirstBoot.log
#>

$ErrorActionPreference = 'Continue'
. "$PSScriptRoot\RPS-Common.ps1"
Start-Transcript -Path "$RPSLogs\2-FirstBoot.log" -Append

$deploy = Get-RPSDeployInfo
$inst   = Find-RPSInstallers
if ($inst) {
    Write-Step "Installers: $inst"
    # Files downloaded with a browser carry a "from the internet" flag that can block silent installs.
    try { Get-ChildItem $inst -Recurse -File | Unblock-File -ErrorAction Stop } catch { Write-Warning "Unblock-File: $_" }
}
else { Write-Warning 'No installers folder found on C: or on any USB drive' }

# ---- 0. Wi-Fi (only if stage 2 saved a connection) ---------------------------
Restore-RPSWiFi

# ---- 1. Vendor setup ----------------------------------------------------------
$vendor = Get-RPSVendor -VendorDir "$PSScriptRoot\Vendors"
if ($vendor -and $vendor.Setup) {
    $ctx = @{ Installers = $(if ($inst) { Join-Path $inst $vendor.Name } else { $null }); Logs = $RPSLogs }
    try { & $vendor.Setup $ctx } catch { Write-Warning "$($vendor.Name) setup failed: $_" }
}

# ---- 2. Windows Update --------------------------------------------------------
# Drivers get two passes (some only appear after their parent driver installs).
# Software gets one: whatever is left needs the restart that follows anyway.
foreach ($pass in @(@('Driver', 2), @('Software', 1))) {
    $type = $pass[0]; $max = $pass[1]; $prev = ''
    for ($i = 1; $i -le $max; $i++) {
        Write-Step "Windows Update $type pass $i"
        $r = Install-WUUpdates -Type $type -TimeoutMin 20
        if (-not $r) { break }
        Write-Host "  Updates: $($r.Count) | Result code: $($r.Result)"
        $r.Titles | ForEach-Object { Write-Host "   - $_" }
        $now = ($r.Titles -join '|')
        if ($r.Count -le 0 -or $now -eq $prev) { break }
        $prev = $now
    }
}

# ---- 3. Hand over to stage 4 --------------------------------------------------
# Keep our own copy of the scripts: OSDCloud's folder is not guaranteed to stay.
$scripts = "$RPSRoot\Scripts"
New-Item -ItemType Directory -Force -Path $scripts | Out-Null
Copy-Item -Path "$PSScriptRoot\*" -Destination $scripts -Recurse -Force
& schtasks.exe /create /tn 'RWW-OSDCloud-PostLogon' /tr "powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scripts\Install-RPSPostLogon.ps1" /sc onlogon /delay 0001:00 /ru SYSTEM /rl HIGHEST /f

Write-Host '--- Summary ---'
Write-Host "Computer name: $env:COMPUTERNAME"
Stop-Transcript
