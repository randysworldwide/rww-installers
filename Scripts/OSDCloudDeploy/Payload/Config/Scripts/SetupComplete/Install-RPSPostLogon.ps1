<#
STAGE 4 of 4 - runs as SYSTEM from the scheduled task "RWW-OSDCloud-PostLogon",
one minute after each sign-in, until the deployment is finished.

  1. Waits until a real user's desktop is up. (Windows' first-run screens run under
     a temporary account, defaultuser0; touching drivers then restarts the screens.)
  2. Runs the vendor module's Update step (Dell: Dell Command Update - BIOS,
     firmware, drivers). The step answers one of:
        'Done'    nothing left to do
        'Reboot'  restart, then run again
        'Retry'   could not run right now, try again in a few minutes
        'Failed'  cannot work on this machine, stop trying
  3. When the answer is 'Done' (or after $MaxPasses tries) it FINISHES:
     turns automatic sign-in off, deletes the stored password and the answer file,
     removes the temporary account and the installers, and removes this task.

A restart shows a 2-minute warning first; "shutdown /a" cancels it.
Log: C:\ProgramData\RWW\OSDCloud\Logs\3-PostLogon.log
#>

$ErrorActionPreference = 'Continue'
. "$PSScriptRoot\RPS-Common.ps1"
Start-Transcript -Path "$RPSLogs\3-PostLogon.log" -Append

$MaxPasses     = 4      # vendor update attempts (restarts included) before giving up and finishing
$RetryWaitMin  = 5      # wait between attempts when the vendor step answers 'Retry'
$done          = "$RPSRoot\deployment.done"
$passFile      = "$RPSRoot\postlogon.passes"

if (Test-Path $done) { Write-Host 'Already finished'; Stop-Transcript; exit 0 }

# Only one copy at a time (the task can fire again while this one is still working).
$created = $false
$mutex = New-Object System.Threading.Mutex($true, 'Global\RWWOSDCloudPostLogon', [ref]$created)
if (-not $created) { Write-Host 'Another instance is running'; Stop-Transcript; exit 0 }

# ---- 1. Wait for a real desktop ---------------------------------------------
# The desktop (explorer.exe) of a real user is running when its owner is not
# defaultuser0 (first-run screens) and not SYSTEM.
function Get-DesktopOwners {
    @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction SilentlyContinue | ForEach-Object {
        $o = Invoke-CimMethod -InputObject $_ -MethodName GetOwner -ErrorAction SilentlyContinue
        if ($o -and $o.User) { $o.User }
    })
}
function Test-RealUserSession {
    return (@(Get-DesktopOwners | Where-Object { $_ -ne 'defaultuser0' -and $_ -ne 'SYSTEM' }).Count -gt 0)
}

$waitUntil = (Get-Date).AddMinutes(90)
$last = ''; $ready = 0
while ($true) {
    $owners = (Get-DesktopOwners) -join ','
    if ($owners -ne $last) { Write-Step "Desktop owners: [$owners]"; $last = $owners }
    if (Test-RealUserSession) { $ready++ } else { $ready = 0 }
    if ($ready -ge 2) { break }                               # seen twice, 30 seconds apart
    if ((Get-Date) -gt $waitUntil) { Write-Warning 'No real user session after 90 minutes; will try again at the next sign-in'; Stop-Transcript; exit 0 }
    Start-Sleep -Seconds 30
}
Write-Step 'A real user session is running; continuing'
Start-Sleep -Seconds 60

# ---- 3. Finish (defined first, called from step 2) -----------------------------
function Complete-Deployment {
    param([string]$Why)
    Write-Step "Finishing: $Why"

    # Automatic sign-in off, stored password gone.
    $wl = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
    Set-ItemProperty -Path $wl -Name 'AutoAdminLogon' -Value '0' -ErrorAction SilentlyContinue
    foreach ($n in 'DefaultPassword', 'AutoLogonCount', 'AutoLogonSID') { Remove-ItemProperty -Path $wl -Name $n -ErrorAction SilentlyContinue }

    # Answer files (they hold the Administrator password).
    foreach ($f in 'C:\Windows\Panther\RPS-Unattend.xml', 'C:\Windows\Panther\unattend.xml', 'C:\Windows\Panther\Unattend\Unattend.xml') { Remove-Item -Path $f -Force -ErrorAction SilentlyContinue }
    & reg.exe delete 'HKLM\SYSTEM\Setup' /v UnattendFile /f 2>$null | Out-Null

    # Temporary first-run account, if Windows created one.
    if (Get-LocalUser -Name 'defaultuser0' -ErrorAction SilentlyContinue) {
        Write-Host 'Removing leftover defaultuser0 account'
        Remove-LocalUser -Name 'defaultuser0' -ErrorAction SilentlyContinue
        Get-CimInstance Win32_UserProfile -ErrorAction SilentlyContinue | Where-Object { $_.LocalPath -like '*\defaultuser0' } | Remove-CimInstance -ErrorAction SilentlyContinue
    }

    # Apps Deploy menu: put its launcher on the Administrator's desktop (if the USB carries it).
    # Done here, not earlier, so nobody starts installing apps while update restarts are still coming.
    $appsDeploy = "$RPSRoot\Installers\AppsDeploy\AppsDeploy.bat"
    $hasMenu = $false
    if (Test-Path $appsDeploy) {
        try {
            Copy-Item $appsDeploy -Destination 'C:\Users\Administrator\Desktop\AppsDeploy.bat' -Force -ErrorAction Stop
            Unblock-File 'C:\Users\Administrator\Desktop\AppsDeploy.bat' -ErrorAction SilentlyContinue
            $hasMenu = $true
            Write-Host 'Apps Deploy menu placed on the Administrator desktop'
        } catch { Write-Warning "Could not place AppsDeploy.bat on the desktop: $_" }
    }

    # Installers copied from the USB: no longer needed.
    Remove-Item -Path "$RPSRoot\Installers" -Recurse -Force -ErrorAction SilentlyContinue
    # Saved Wi-Fi connection (plain-text password). Stage 3 already deletes it; this is the safety net.
    Remove-Item -Path "$RPSRoot\WiFi" -Recurse -Force -ErrorAction SilentlyContinue

    Write-Host 'Enabled local accounts:'
    Get-LocalUser -ErrorAction SilentlyContinue | Where-Object Enabled | Format-Table Name, Enabled -AutoSize | Out-String | Write-Host

    Set-Content -Path $done -Value "$(Get-Date -Format s) $Why"
    & schtasks.exe /delete /tn 'RWW-OSDCloud-PostLogon' /f | Out-Null

    # A note the tech can see: the deployment is done when this file appears.
    try {
        $note = "RANDYS deployment finished $(Get-Date -Format 'yyyy-MM-dd HH:mm') on $env:COMPUTERNAME.`r`nResult: $Why`r`nLogs: $RPSLogs`r`n`r`nNext: apps ($(if ($hasMenu) { 'run AppsDeploy.bat on this desktop' } else { 'AppsDeploy' })), domain join, OU. Install the Automate agent from the Apps Deploy menu. Delete this file when done."
        Set-Content -Path 'C:\Users\Administrator\Desktop\RANDYS deployment finished.txt' -Value $note -ErrorAction Stop
    } catch { }
}

function Request-Reboot {
    if (-not (Test-RealUserSession)) { Write-Warning 'No real user session; not restarting now (the next sign-in continues)'; return }
    Write-Step 'Restart required; restarting in 2 minutes (shutdown /a cancels)'
    & shutdown.exe /r /t 120 /c 'Finishing firmware and driver updates. Run shutdown /a to cancel.'
}

# ---- 2. Vendor updates --------------------------------------------------------
$vendor = Get-RPSVendor -VendorDir "$PSScriptRoot\Vendors"
if (-not ($vendor -and $vendor.Update)) {
    Complete-Deployment 'no vendor update step for this manufacturer'
    Stop-Transcript; exit 0
}

while ($true) {
    $pass = 1 + [int](Get-Content $passFile -ErrorAction SilentlyContinue | Select-Object -First 1)
    Set-Content $passFile $pass
    Write-Step "$($vendor.Name) update pass $pass of $MaxPasses"

    $ctx = @{ Installers = "$RPSRoot\Installers\$($vendor.Name)"; Logs = $RPSLogs; Pass = $pass }
    $answer = 'Retry'
    try { $answer = [string](& $vendor.Update $ctx | Select-Object -Last 1) } catch { Write-Warning "$($vendor.Name) update failed: $_" }
    Write-Step "$($vendor.Name) update answered: $answer"

    if ($answer -eq 'Done') { Complete-Deployment "$($vendor.Name) reports nothing left to update"; break }
    if ($answer -eq 'Failed') { Complete-Deployment "$($vendor.Name) updates were NOT applied - check the logs"; break }
    if ($pass -ge $MaxPasses) { Complete-Deployment "gave up after $pass passes (last answer: $answer) - check the logs"; if ($answer -eq 'Reboot') { Request-Reboot }; break }
    if ($answer -eq 'Reboot') { Request-Reboot; break }          # the task runs again after the restart
    Write-Step "Trying again in $RetryWaitMin minutes"
    Start-Sleep -Seconds ($RetryWaitMin * 60)
}
Stop-Transcript
