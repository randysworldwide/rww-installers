#Requires -Version 5.1
<#
.SYNOPSIS
    AppsDeploy v2 -- worker process. A plain console PowerShell process
    with NO UI of any kind: it executes the job plan and writes
    level-tagged lines to the run log, which the UI process tails.

.DESCRIPTION
    Repo: randysworldwide/rww-installers
    Path: Scripts/AppsDeploy2/AppsDeploy-Worker.ps1

    WHY A SEPARATE PROCESS: v1 ran installs on a background runspace
    inside the GUI process, and the GUI suffered a recurring total
    freeze that survived four separate root-cause fixes (STA apartment,
    WaitForExit->polling, marquee removal, scheduled-task priority) --
    never fully solved. v2 makes that freeze STRUCTURALLY impossible:
    the worker shares no thread, message pump, apartment, or priority
    class with any window. The only contract between the processes is
    this log file.

    LOG PROTOCOL (one line per event):
      [yyyy-MM-dd HH:mm:ss] [LEVEL] message
        LEVEL: INFO, WARN, ERROR, SUCCESS, CMD
      ::STEP::<i>/<n>::<app name>::<Install|Uninstall|Update|Repair>   (machine line)
      ::RESULT::<app name>::<OK|FAILED>                  (machine line)
      ::DONE::<overall exit code>                        (machine line)
      ::RESTART::<app names>                             (machine line)
        Written just before ::DONE:: when a finished step said the PC
        must be restarted to complete it.
      ::ASK::<n>::<app name>                             (machine line)
        A step failed because Windows Installer was busy with another
        installation (1618). The front-end asks the tech whether to try
        again and answers by writing "<n>:YES", "<n>:NO" or "<n>:AUTO"
        (its 10-minute timer ran out) to "<LogFile>.retry".
    Machine lines (::) drive the UI's header/status; they are not
    rendered as log text. Everything else is for humans, colorized by
    level tag.

    DESIRED-STATE SEMANTICS: before acting on a step, Detect runs again
    -- an Install target already present (or Uninstall target already
    absent) is logged and counted OK with no action, so a plan built
    from a stale scan can never do redundant or destructive work. After
    acting, Detect runs again as the verification: detection is the
    ground truth, exit codes are advisory (a lesson paid for repeatedly
    in v1 -- e.g. the null-ExitCode bug that failed a successful ZAC
    install).

.PARAMETER JobFile
    JSON job plan written by the UI:
      { "Interactive": false, "Steps": [ {"Name":"...","Action":"Install"} ] }
    An Update step may carry "Version" (the exact version to go to) and
    "VersionId" (the winget package id that version is published under);
    without them an update goes to the newest version. It may also
    carry "Method": the name of an alternate install method from the
    manifest entry's Methods list, chosen in the menu. It may also
    carry "Expect": the version the menu showed as the result (the
    newest, or the one picked). An update that leaves the app below
    that, with its version unchanged, is a failure.
    A step may carry "Interactive": true (the row's wrench in the GUI),
    which shows the vendor's own installer window for THAT step; the
    top-level flag still forces every step interactive (kept for jobs
    written by hand or by older front-ends).

.PARAMETER CleanupApp
    Cancel-sweep mode: best-effort uninstall of ONE app, used by the UI
    after killing a cancelled in-flight step. MSI installs roll back on
    their own when killed; this sweep catches non-MSI remnants.
#>

[CmdletBinding()]
param(
    [string]$JobFile,
    [Parameter(Mandatory)][string]$LogFile,
    # Default resolved in the body -- $PSScriptRoot is not reliably
    # populated during param() default evaluation (same real-machine
    # failure the UI hit). The UI always passes -ManifestPath explicitly
    # anyway; this guard covers running the worker by hand.
    [string]$ManifestPath,
    [string]$CleanupApp,
    [string]$CleanupAction = 'Uninstall'
)

$ErrorActionPreference = 'Stop'
# PS 5.1 does not always offer TLS 1.2 by default; vendor download
# endpoints require it. -bor keeps whatever is already enabled.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072
if ([string]::IsNullOrWhiteSpace($ManifestPath)) {
    $workerRoot = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
    $ManifestPath = Join-Path $workerRoot 'AppsDeploy-Manifest.ps1'
}
$StageRoot = "$env:ProgramData\RWW\AppsDeploy\Stage"

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = "[{0}] [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    for ($try = 1; $try -le 5; $try++) {
        try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8; break }
        catch { Start-Sleep -Milliseconds (40 * $try) }
    }
}

function Write-Machine {
    param([string]$Line)
    for ($try = 1; $try -le 5; $try++) {
        try { Add-Content -LiteralPath $LogFile -Value $Line -Encoding UTF8; break }
        catch { Start-Sleep -Milliseconds (40 * $try) }
    }
}

function Test-IsSystem {
    [Security.Principal.WindowsIdentity]::GetCurrent().IsSystem
}

function Resolve-WinGet {
    $cmd = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidate = Get-ChildItem "$env:ProgramFiles\WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe" -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending | Select-Object -First 1
    if ($candidate) { return $candidate.FullName }
    return $null
}

function Get-WingetErrorHint {
    # Plain-language hints for winget's most common HRESULTs, so the log
    # explains failures instead of just printing a negative number.
    param([int]$Code)
    switch ($Code) {
        -1978335212 { 'no matching installed package was found (0x8A150014)' }
        -1978335215 { 'installer hash mismatch (0x8A150011) -- the community manifest is out of date for this app right now; retrying will not help until the manifest catches up' }
        -1978335216 { 'no applicable installer for this system/scope (0x8A150010)' }
        -1978335217 { 'source data missing (0x8A15000F) -- the winget source cache on this machine is stale or incomplete' }
        -1978335221 { 'the configured winget sources are invalid (0x8A15000B)' }
        -1978335211 { 'no winget sources are defined on this machine (0x8A150015)' }
        -1978335224 { 'the download failed (0x8A150008)' }
        -1978335226 { 'the installer itself reported failure (0x8A150006)' }
        default     { $null }
    }
}

# winget codes that indicate a SOURCE problem rather than an app problem
# -- worth an automatic 'winget source update' and one retry, then a
# one-time 'winget source reset --force' escalation (the documented fix
# for a machine-wide 0x8A15000F; confirmed needed on WSWA1ITG070).
$script:WingetSourceErrorCodes = @(-1978335217, -1978335221, -1978335211)

# winget codes that mean NOTHING ran -- no installer was ever launched.
# For Install/Uninstall, detection catches these on its own. For UPDATE
# they matter: detection can only see 'still installed', which is true
# whether or not an update happened, so these codes are the only honest
# failure signal (confirmed on WSWA1ITG070: a fully broken winget
# produced an all-green 12-app update run).
$script:WingetNothingRanCodes = @(
    -1978335217, -1978335221, -1978335211,   # source data missing / invalid / none defined
    -1978335224,                              # download failed
    -1978335215,                              # installer hash mismatch (refused to run it)
    -1978335216,                              # no applicable installer
    -1978335212                               # no matching package found
)

# Set $true when even a source reset could not revive winget: every
# later winget step this run is skipped instead of burning three
# attempts each.
$script:WingetSourceDead = $false
# Why winget was declared dead, shown on every skipped step.
$script:WingetDeadReason = 'every self-heal attempt earlier in this run failed. See the first failed step above for the root-cause check; this machine needs hands-on diagnosis.'

function Get-InteractiveUser {
    # The user signed in at the console (DOMAIN\name), or $null when
    # nobody is (or it cannot be determined).
    try { return [string](Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop).UserName } catch { return $null }
}
# The final winget exit code of the most recent Winget engine step.
$script:LastWingetCode = $null
# Log the winget client version once per run (first winget step), so a
# stale client is visible in every log without the tech checking.
$script:WingetVersionLogged = $false

function Clear-WingetSourceCache {
    # The 'winget' source is not just a list entry: its DATA is a
    # per-user MSIX package (Microsoft.Winget.Source) plus cache folders
    # under the App Installer package's own app data. 'winget source
    # reset' rewrites the source LIST but never touches that cached
    # data, and reinstalling the same App Installer version does not
    # clear package data either -- which is exactly how a corrupted
    # cache survives both (CONFIRMED on WSWA1ITG070: 0x8A15000F through
    # a reset AND a client reinstall). Removing the package and the
    # cache folders forces winget to re-download the source from
    # scratch on the next 'source update'.
    Write-Log "Purging winget's cached source data so it re-downloads from scratch..." 'WARN'
    $srcPkg = @(Get-AppxPackage -Name 'Microsoft.Winget.Source' -ErrorAction SilentlyContinue)
    if ($srcPkg.Count -gt 0) {
        Write-Log ("Removing the cached source package (Microsoft.Winget.Source {0})..." -f $srcPkg[0].Version)
        try { $srcPkg | Remove-AppxPackage -ErrorAction SilentlyContinue } catch {}
    } else {
        # Not conclusive by itself: older winget kept the index as this
        # package, newer clients keep it inside App Installer's app data
        # (which the folder purge below clears either way).
        Write-Log "The Microsoft.Winget.Source package is not present (newer winget versions keep the index in App Installer's app data instead -- the folder purge below covers that)."
    }
    foreach ($sub in @('LocalState', 'LocalCache', 'TempState')) {
        $p = Join-Path $env:LOCALAPPDATA "Packages\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\$sub"
        if (Test-Path -LiteralPath $p) {
            # Keep score on purpose: deletions that fail silently would
            # hide the broken-permissions case, where winget cannot
            # write its own cache ('source update' says Done, nothing
            # lands, reads find 'data missing').
            $gone = 0; $stuck = 0
            foreach ($it in @(Get-ChildItem -LiteralPath $p -Force -ErrorAction SilentlyContinue)) {
                try { Remove-Item -LiteralPath $it.FullName -Recurse -Force -ErrorAction Stop; $gone++ }
                catch { $stuck++ }
            }
            if ($stuck -gt 0) {
                Write-Log ("  {0}: removed {1} item(s), but {2} COULD NOT be removed (locked or access denied). Broken permissions here would explain winget failing to keep its cache -- the App Installer package reset rebuilds these folders." -f $sub, $gone, $stuck) 'WARN'
            } else {
                Write-Log ("  {0}: removed {1} item(s)." -f $sub, $gone)
            }
        }
    }
    $tw = Join-Path $env:TEMP 'WinGet'
    if (Test-Path -LiteralPath $tw) {
        try { Remove-Item -LiteralPath $tw -Recurse -Force -ErrorAction SilentlyContinue } catch {}
    }
}

function Get-WingetServedVersion {
    # What App Installer version does this URL actually serve? The
    # download links redirect to an asset URL that carries the release
    # tag -- follow the redirects WITHOUT downloading and read the tag,
    # so a ~200 MB download can be skipped when it would change nothing
    # (CONFIRMED: the bundle 'installed' in one second and the version
    # did not move, because the served version was already installed).
    param([string]$Url)
    for ($hop = 0; $hop -lt 6; $hop++) {
        if ($Url -match '[/_]v(\d+(\.\d+){1,3})[/_]') { return $Matches[1] }
        try {
            $rq = [System.Net.HttpWebRequest]::Create($Url)
            $rq.Method = 'HEAD'
            $rq.AllowAutoRedirect = $false
            $rq.UserAgent = 'RWW-AppsDeploy/2'
            $rs = $rq.GetResponse()
            try { $loc = $rs.Headers['Location'] } finally { $rs.Close() }
        } catch { return $null }
        if (-not $loc) { return $null }
        $Url = (New-Object System.Uri((New-Object System.Uri($Url)), $loc)).AbsoluteUri
    }
    return $null
}

function Test-WingetCdn {
    # The decisive verdict when every self-heal rung has failed: fetch
    # the source index DIRECTLY from winget's CDN and look at what
    # actually comes back. A real index is an MSIX package (a ZIP, so
    # the first two bytes are 'PK'); a web filter or SSL-inspection
    # appliance that intercepts the URL returns HTML, an error page, or
    # an empty body -- which winget writes out and then cannot read:
    # 'Data required by the source is missing'.
    foreach ($u in @('https://cdn.winget.microsoft.com/cache/source2.msix',
                     'https://cdn.winget.microsoft.com/cache/source.msix')) {
        try {
            $rq = [System.Net.HttpWebRequest]::Create($u)
            $rq.UserAgent = 'winget-cli'
            $rq.Timeout = 15000
            $rs = $rq.GetResponse()
            try {
                $len = $rs.ContentLength
                $ct = [string]$rs.ContentType
                $st = $rs.GetResponseStream()
                $buf = New-Object byte[] 2
                $n = $st.Read($buf, 0, 2)
                $sig = if ($n -eq 2) { [System.Text.Encoding]::ASCII.GetString($buf) } else { '' }
            } finally { $rs.Close() }
            if ($sig -eq 'PK') {
                Write-Log ("Direct check of {0}: a real package came back (PK signature, {1:N1} MB, '{2}') -- the CDN is reachable and serving valid data, so the problem is on this machine, not the network. Next: Settings > Apps > App Installer > Advanced options > RESET, or check HKLM\SOFTWARE\Policies\Microsoft\Windows\AppInstaller for policies." -f $u, ($len / 1MB), $ct) 'WARN'
            } else {
                Write-Log ("Direct check of {0}: did NOT get a package back (first bytes '{1}', content-type '{2}', length {3}) -- something on the network is intercepting or rewriting winget's index downloads. THAT is the root cause: check the firewall/web filter/SSL inspection for cdn.winget.microsoft.com." -f $u, $sig, $ct, $len) 'ERROR'
            }
            return
        } catch {
            Write-Log ("Direct check of {0} failed outright: {1}" -f $u, $_.Exception.Message) 'WARN'
        }
    }
    Write-Log "Neither source index URL on cdn.winget.microsoft.com could be fetched at all -- the CDN is being blocked on this network. THAT is the root cause: allow cdn.winget.microsoft.com through the firewall/web filter." 'ERROR'
}

function Repair-WingetClient {
    # Last self-heal rung: the sources were reset AND their cached data
    # purged, yet winget still cannot read them -- update the winget
    # CLIENT (the App Installer package) itself. Returns $true when an
    # update actually landed and a retry is worth making.
    param([string]$InstalledVersion)
    if (Test-IsSystem) {
        Write-Log "Running as SYSTEM -- the App Installer package cannot be updated from this context." 'WARN'
        return $false
    }
    # Two places serve the client bundle, and they are NOT in sync:
    # GitHub's 'latest' release alias is often a release ahead of
    # aka.ms/getwinget (CONFIRMED: aka.ms served the already-installed
    # v1.29.290 while a newer stable existed). A source index that has
    # moved ahead of the installed client is the classic persistent
    # 0x8A15000F, so check BOTH and take the newest. Skip the ~200 MB
    # download when nothing newer is served -- reinstalling the same
    # version is a one-second no-op that fixes nothing.
    $instV = $null
    if ($InstalledVersion -match '(\d+(\.\d+){1,3})') { try { $instV = [version]$Matches[1] } catch {} }
    # Cheapest fix first, before any download: MSIX registrations are
    # PER-USER, so a newer App Installer can already be staged on the
    # machine without being registered for THIS user (CONFIRMED on
    # WSWA1ITG070: one profile ran a 1.30 preview that worked while the
    # tool's profile was registered at 1.29 and broken). Registering the
    # staged package costs one command and no download.
    try {
        $staged = @(Get-AppxPackage -AllUsers -Name 'Microsoft.DesktopAppInstaller' -ErrorAction SilentlyContinue |
            Sort-Object { [version]$_.Version } -Descending)
        if ($staged.Count -gt 0 -and $instV -and ([version]$staged[0].Version) -gt $instV) {
            Write-Log ("A newer App Installer (v{0}) is already staged on this machine but not registered for this user (running v{1}) -- registering the staged one." -f $staged[0].Version, $instV) 'WARN'
            Add-AppxPackage -RegisterByFamilyName -MainPackage 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe' -ErrorAction Stop
            Write-Log "Registered the staged App Installer for this user."
            return $true
        }
    } catch {
        Write-Log "Could not register the staged App Installer: $($_.Exception.Message)" 'WARN'
    }
    $candidates = @(
        'https://github.com/microsoft/winget-cli/releases/latest/download/Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle',
        'https://aka.ms/getwinget'
    )
    $bestUrl = $null; $bestVer = $null
    foreach ($u in $candidates) {
        $vText = Get-WingetServedVersion -Url $u
        if (-not $vText) { continue }
        $v = $null
        try { $v = [version]$vText } catch {}
        if ($v) {
            Write-Log "Available App Installer: v$vText from $($u -replace '^https://([^/]+).*', '$1')"
            if (-not $bestVer -or $v -gt $bestVer) { $bestVer = $v; $bestUrl = $u }
        }
    }
    if ($bestVer -and $instV -and $bestVer -le $instV) {
        Write-Log "The newest App Installer served anywhere (v$bestVer) is not newer than the installed v$instV -- the client is current, so updating it would change nothing. Skipping the download." 'WARN'
        return $false
    }
    if ($bestVer) { Write-Log "Newer App Installer found: v$bestVer (installed: $InstalledVersion) -- downloading it." }
    $dlUrl = if ($bestUrl) { $bestUrl } else { 'https://aka.ms/getwinget' }
    # Preferred: Windows' own repair cmdlet (ships with Win11 24H2+).
    if (Get-Command Repair-WinGetPackageManager -ErrorAction SilentlyContinue) {
        Write-Log "Updating the winget client with Windows' built-in Repair-WinGetPackageManager..." 'WARN'
        try {
            Repair-WinGetPackageManager -Latest -Force -ErrorAction Stop | Out-Null
            Write-Log "Repair-WinGetPackageManager completed."
            return $true
        } catch {
            Write-Log "Repair-WinGetPackageManager failed: $($_.Exception.Message)" 'WARN'
        }
    }
    # Fallback: pull the newest App Installer bundle from whichever
    # candidate served the newest version and install it for this user.
    try {
        if (-not (Test-Path $StageRoot)) { New-Item -Path $StageRoot -ItemType Directory -Force | Out-Null }
        $bundle = Join-Path $StageRoot 'DesktopAppInstaller.msixbundle'
        Invoke-LoggedDownload -Url $dlUrl -OutFile $bundle
        Write-Log "Installing the latest App Installer package (this is what updates winget)..." 'WARN'
        Add-AppxPackage -Path $bundle -ForceApplicationShutdown -ErrorAction Stop
        Remove-Item -LiteralPath $bundle -Force -ErrorAction SilentlyContinue
        Write-Log "App Installer updated."
        return $true
    } catch {
        Write-Log "Could not update the App Installer package: $($_.Exception.Message)" 'ERROR'
        return $false
    }
}

function Restore-ExplorerIfKilled {
    # Confirmed real behavior (7-Zip uninstall incident, RestartManager
    # events 10010+10006): a silent uninstall of an app with shell
    # extensions can shut down explorer.exe and fail to restart it.
    # Skipped as SYSTEM -- explorer belongs to user sessions there and
    # SYSTEM relaunching it would put an explorer in the wrong session.
    if (Test-IsSystem) { return }
    if (-not (Get-Process -Name explorer -ErrorAction SilentlyContinue)) {
        Write-Log "explorer.exe is not running -- an uninstaller's Restart Manager step likely killed it. Relaunching." 'WARN'
        try { Start-Process explorer.exe } catch {}
    }
}

function Invoke-ProcessStep {
    # Launches + waits with the two hard-won v1 fixes baked in (.Handle
    # caching for the null-ExitCode gotcha; HasExited polling instead of
    # a blocking WaitForExit), AND captures the child's stdout/stderr
    # into the run log. ADDED AFTER REAL DEBUGGING PAIN: winget failures
    # were reaching the log only as bare exit codes, because the child's
    # console text died with the hidden worker window -- every diagnosis
    # meant decoding HRESULTs by hand. GUI installers emit nothing, so
    # this costs silent runs nothing.
    param(
        [string]$FilePath,
        [string]$Arguments,
        [int]$TimeoutSeconds = 1800,
        # Optional: what to write to the log in place of the real
        # arguments, for a command line that carries a secret (the
        # SentinelOne site token).
        [string]$LogArguments,
        # Optional: engines can supply a probe that reports progress for
        # children that print NOTHING (ODT/Click-to-Run). Called every
        # ProbeIntervalSeconds during the wait; exceptions are swallowed.
        [scriptblock]$ProgressProbe,
        [int]$ProbeIntervalSeconds = 30
    )
    Write-Log "Running: $FilePath $(if ($LogArguments) { $LogArguments } else { $Arguments })" 'CMD'

    $outFile = Join-Path $env:TEMP ('rww-out-' + [guid]::NewGuid().ToString('N') + '.txt')
    $errFile = Join-Path $env:TEMP ('rww-err-' + [guid]::NewGuid().ToString('N') + '.txt')
    try {
        if ([string]::IsNullOrWhiteSpace($Arguments)) {
            $proc = Start-Process -FilePath $FilePath -PassThru -NoNewWindow -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        } else {
            $proc = Start-Process -FilePath $FilePath -ArgumentList $Arguments -PassThru -NoNewWindow -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        }
    } catch {
        Write-Log "Failed to start the process: $($_.Exception.Message)" 'ERROR'
        return $null
    }
    $null = $proc.Handle

    # LIVE output relay: read the capture files WHILE the child runs and
    # log new complete lines each second, so the tech sees winget's (or
    # any CLI's) output as it happens instead of one burst after exit
    # (CONFIRMED need: a whole winget run used to land at a single
    # timestamp, leaving minutes of apparent silence). UTF-8 StreamReader
    # on purpose -- PS 5.1's ANSI default mojibakes winget -- and the
    # reader's decoder is stateful, so multibyte chars split across polls
    # survive. Progress-bar lines (block-drawing chars) are dropped.
    $readers = @()
    foreach ($pair in @(@($outFile, 'INFO'), @($errFile, 'WARN'))) {
        $r = @{ Path = $pair[0]; Level = $pair[1]; Reader = $null; Buffer = '' }
        try {
            $fs = [System.IO.File]::Open($pair[0], 'OpenOrCreate', 'Read', 'ReadWrite')
            $r.Reader = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
        } catch {}
        $readers += , $r
    }
    $relayNew = {
        param($r, [bool]$Final)
        if (-not $r.Reader) { return }
        try { $chunk = $r.Reader.ReadToEnd() } catch { return }
        if ($chunk) { $r.Buffer += ($chunk -replace '\x08', '') }
        if (-not $r.Buffer) { return }
        $parts = $r.Buffer -split '[\r\n]+', -1
        if ($Final) { $r.Buffer = ''; $upto = $parts.Count }
        else        { $r.Buffer = $parts[-1]; $upto = $parts.Count - 1 }   # keep any partial last line
        for ($i = 0; $i -lt $upto; $i++) {
            $l = $parts[$i].Trim()
            if ($l -and $l -notmatch '[\u2580-\u259F]' -and $l -notmatch '^[\s\\|/\-]+$') {
                Write-Log ("  > " + $l) $r.Level
                # A child (winget) reporting that the installer IT ran
                # hit the one-install-at-a-time lock.
                if ($l -match 'exit code:?\s*1618\b' -or $l -match 'Another installation is already in progress') { $script:InstallerBusy = $true }
                # ...or that the install needs a restart to finish
                # (CONFIRMED wording from winget after an Acrobat Reader
                # update: 'Restart your PC to finish installation.').
                if ($l -match '(?i)restart your (pc|computer|device) to finish|(restart|reboot) (is )?(required|needed)') { $script:RestartNeeded = $true }
            }
        }
    }

    $elapsed = 0
    $nextProbe = $ProbeIntervalSeconds
    while (-not $proc.HasExited -and $elapsed -lt $TimeoutSeconds) {
        Start-Sleep -Seconds 1
        $elapsed += 1
        foreach ($r in $readers) { & $relayNew $r $false }
        if ($ProgressProbe -and $elapsed -ge $nextProbe) {
            $nextProbe += $ProbeIntervalSeconds
            try { & $ProgressProbe } catch {}
        }
    }
    $exitVal = $null
    if (-not $proc.HasExited) {
        Write-Log "Process did not finish within ${TimeoutSeconds}s -- killing it." 'ERROR'
        try { $proc.Kill() } catch {}
        Start-Sleep -Seconds 1
    } else {
        $exitVal = $proc.ExitCode
        # 1618 = ERROR_INSTALL_ALREADY_RUNNING (msiexec and most setup
        # bundles); -1978334974 = winget's wrapper for the same thing.
        # The step loop reads this flag to offer a retry.
        if ($exitVal -in @(1618, -1978334974)) { $script:InstallerBusy = $true }
        # 3010 / 1641 = Windows Installer 'restart required' / 'restart
        # started'; the other two are winget's restart-needed codes.
        if ($exitVal -in @(3010, 1641, -1978334967, -1978334966)) { $script:RestartNeeded = $true }
    }

    Start-Sleep -Milliseconds 300   # let the child's last buffered writes land
    foreach ($r in $readers) {
        & $relayNew $r $true
        if ($r.Reader) { try { $r.Reader.Close() } catch {} }
        Remove-Item -LiteralPath $r.Path -Force -ErrorAction SilentlyContinue
    }
    return $exitVal
}

function Test-MsiBusy {
    # Is a Windows Installer transaction running right now? $true/$false,
    # or $null when it cannot be told. Windows Installer holds the
    # Global\_MSIExecute mutex for the length of an install.
    try {
        $m = $null
        try { $m = [System.Threading.Mutex]::OpenExisting('Global\_MSIExecute') }
        catch [System.Threading.WaitHandleCannotBeOpenedException] { return $false }
        try {
            $got = $false
            try { $got = $m.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $got = $true }
            if ($got) { $m.ReleaseMutex(); return $false }
            return $true
        } finally { $m.Close() }
    } catch { return $null }
}

function Write-MsiHolders {
    # Best effort: name the installer that is holding things up.
    try {
        $procs = @(Get-CimInstance Win32_Process -Filter "Name='msiexec.exe'" -ErrorAction Stop |
            Where-Object { $_.CommandLine -and $_.CommandLine -notmatch '(?i)\s/V\s*$' -and $_.CommandLine -notmatch '(?i)-Embedding' })
        foreach ($p in $procs) { Write-Log ("  Installer running now: " + $p.CommandLine.Trim()) 'WARN' }
        if ($procs.Count -eq 0) { Write-Log "  No other installer command line is visible (it may be Windows Update or an install driven by a service)." 'WARN' }
    } catch {}
}

$script:AskSeq = 0
function Request-BusyRetry {
    # Asks the front-end whether to try a step again after Windows
    # Installer was busy. Returns YES, NO or AUTO (nobody answered).
    param([string]$AppName, [string]$Action)
    $script:AskSeq++
    $id = $script:AskSeq
    $ansFile = "$LogFile.retry"
    Remove-Item -LiteralPath $ansFile -Force -ErrorAction SilentlyContinue
    Write-Log "$AppName $Action could not run: Windows is busy with ANOTHER installation (code 1618), and only one can run at a time." 'WARN'
    Write-MsiHolders
    Write-Log "Try $AppName again? Waiting for an answer -- with none in 10 minutes it is tried again once." 'WARN'
    Write-Machine "::ASK::${id}::$AppName"

    # The front-end runs the 10-minute timer; this longer deadline only
    # covers a front-end that has gone away.
    $deadline = (Get-Date).AddSeconds(660)
    $toldFree = $false
    $n = 0
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 1
        $n++
        if (Test-Path -LiteralPath $ansFile) {
            $txt = ''
            try { $txt = [string](Get-Content -LiteralPath $ansFile -Raw) } catch {}
            if ($txt -match "^\s*${id}:(YES|NO|AUTO)") {
                $ans = $Matches[1]
                Remove-Item -LiteralPath $ansFile -Force -ErrorAction SilentlyContinue
                return $ans
            }
        }
        if (-not $toldFree -and ($n % 10) -eq 0 -and (Test-MsiBusy) -eq $false) {
            $toldFree = $true
            Write-Log "Windows Installer now reports no installation in progress -- trying again should go through." 'SUCCESS'
        }
    }
    return 'AUTO'
}

function Invoke-WingetFromCatalog {
    # Installs one exact package version by handing winget that
    # version's catalog entry (its manifest files, fetched from the
    # public winget catalog) instead of letting it look the version up
    # in its own index. For a winget whose index is behind (CONFIRMED on
    # WSWA1ITG070: after a clean 'source update' it still offered Node
    # 26.13.1 and Acrobat Reader 26.003.22110 with newer versions
    # published). winget still does the download, the hash check and the
    # silent install. Returns winget's exit code, or $null when it never
    # got that far.
    param([string]$Winget, [string]$Id, [string]$Version, [string]$Mode, [bool]$Interactive, [bool]$MachineScope)
    $dir = Join-Path $StageRoot ('Manifest\' + $Id + '\' + $Version)
    try {
        $parts = $Id.Split('.')
        $base = $parts[0].Substring(0, 1).ToLower() + '/' + ($parts -join '/') + '/' + $Version + '/'
        $verText = Get-WingetCatalogText -Path ($base + $Id + '.yaml')
        $locale = if ($verText -match '(?m)^DefaultLocale:\s*(\S+)') { $Matches[1].Trim('"', "'") } else { 'en-US' }
        $files = [ordered]@{}
        $files[$Id + '.yaml'] = $verText
        $files[$Id + '.installer.yaml'] = Get-WingetCatalogText -Path ($base + $Id + '.installer.yaml')
        $files[$Id + '.locale.' + $locale + '.yaml'] = Get-WingetCatalogText -Path ($base + $Id + '.locale.' + $locale + '.yaml')
        if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
        New-Item -Path $dir -ItemType Directory -Force | Out-Null
        foreach ($k in $files.Keys) { [System.IO.File]::WriteAllText((Join-Path $dir $k), [string]$files[$k]) }
    } catch {
        Write-Log "Could not read the catalog entry for $Id $Version ($($_.Exception.Message))." 'ERROR'
        return $null
    }

    # winget only accepts manifest files from disk while its
    # 'LocalManifestFiles' admin setting is on. Turn it on for this one
    # command if it is off, and put it back afterwards.
    $wasOn = $false
    try {
        $cfg = (@(& $Winget settings export 2>$null) -join "`n") | ConvertFrom-Json
        $wasOn = [bool]$cfg.adminSettings.LocalManifestFiles
    } catch {}
    if (-not $wasOn) {
        $en = Invoke-ProcessStep -FilePath $Winget -Arguments 'settings --enable LocalManifestFiles'
        if ($en -ne 0) {
            Write-Log "winget would not allow local manifest files (exit $en) -- a policy may forbid it. The update cannot be applied this way." 'ERROR'
            return $null
        }
    }
    try {
        $mfArgs = @('install', '--manifest', ('"' + $dir + '"'), $Mode, '--accept-source-agreements', '--accept-package-agreements', '--force')
        if (-not $Interactive) { $mfArgs += '--disable-interactivity' }
        if ($MachineScope) { $mfArgs += @('--scope', 'machine') }
        # winget marks an installer downloaded from a local manifest as
        # 'from the Internet', and Windows then stops an .exe installer
        # with an 'Open File - Security Warning' Run/Cancel box that a
        # silent run just sits behind (CONFIRMED: VS Code and Acrobat
        # Reader updates both waited on it; Node's .msi did not). The
        # installer is the one named in Microsoft's catalog and winget
        # has checked its hash, so tell Windows to skip that zone check
        # for this one command. Child processes inherit the variable.
        $oldZone = $env:SEE_MASK_NOZONECHECKS
        $env:SEE_MASK_NOZONECHECKS = '1'
        try {
            $code = Invoke-ProcessStep -FilePath $Winget -Arguments ($mfArgs -join ' ')
        } finally {
            if ($null -eq $oldZone) { Remove-Item Env:SEE_MASK_NOZONECHECKS -ErrorAction SilentlyContinue } else { $env:SEE_MASK_NOZONECHECKS = $oldZone }
        }
        if ($null -ne $code) { Write-Log "winget install exit code: $code" }
        return $code
    } finally {
        if (-not $wasOn) { [void](Invoke-ProcessStep -FilePath $Winget -Arguments 'settings --disable LocalManifestFiles') }
    }
}

function Write-MsiFailureExcerpt {
    # Copies the part of a verbose Windows Installer log that says WHY
    # an install failed into the run log, then deletes the verbose log.
    # Exit code 1603 on its own only means 'fatal error'; the reason is
    # the lines just before the first 'Return value 3'. The verbose log
    # is not kept and secret-looking lines are skipped, because a
    # verbose log dumps every property (the Automate site transform
    # carries the server password).
    param([string]$Path)
    try {
        if (-not (Test-Path -LiteralPath $Path)) { Write-Log "No Windows Installer log was written ($Path)." 'WARN'; return }
        $lines = @(Get-Content -LiteralPath $Path -ErrorAction Stop)
        $safe = { param($t) $t -and $t.Trim() -and $t -notmatch '(?i)pass|token|secret|\bkey\b|Property\(' }
        $out = New-Object System.Collections.Generic.List[string]
        $hit = -1
        for ($k = 0; $k -lt $lines.Count; $k++) { if ($lines[$k] -match 'Return value 3') { $hit = $k; break } }
        if ($hit -ge 0) {
            $from = [Math]::Max(0, $hit - 15)
            for ($k = $from; $k -le $hit; $k++) { if (& $safe $lines[$k]) { $out.Add($lines[$k].Trim()) } }
        }
        $extra = 0
        foreach ($l in $lines) {
            if ($extra -ge 8) { break }
            if ($l -match 'Error \d{4}\.|returned actual error code|Product: .* -- ') {
                $t = $l.Trim()
                if ((& $safe $t) -and -not $out.Contains($t)) { $out.Add($t); $extra++ }
            }
        }
        if ($out.Count -eq 0) {
            Write-Log "The Windows Installer log has no 'Return value 3' or error lines to show." 'WARN'
        } else {
            Write-Log "What Windows Installer recorded around the failure:" 'WARN'
            foreach ($t in $out) { Write-Log ("  | " + $(if ($t.Length -gt 400) { $t.Substring(0, 400) + ' ...' } else { $t })) 'WARN' }
        }
    } catch {
        Write-Log "Could not read the Windows Installer log: $($_.Exception.Message)" 'WARN'
    } finally {
        Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-LoggedDownload {
    # Streamed download that logs progress every ~3 seconds, so a long
    # download shows life in the Progress window instead of minutes of
    # silence (CONFIRMED need: the Chrome MSI download took 5+ silent
    # minutes and looked frozen). Throws on failure -- callers catch.
    param([Parameter(Mandatory)][string]$Url, [Parameter(Mandatory)][string]$OutFile)
    Write-Log "Downloading $Url"
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.AllowAutoRedirect = $true
    $req.UserAgent = 'RWW-AppsDeploy/2'
    $resp = $req.GetResponse()
    try {
        $total = [long]$resp.ContentLength   # -1 when the server does not say
        $in  = $resp.GetResponseStream()
        $out = [System.IO.File]::Create($OutFile)
        try {
            $buf = New-Object byte[] 262144
            $got = [long]0
            $lastNote = Get-Date
            while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
                $out.Write($buf, 0, $n)
                $got += $n
                if (((Get-Date) - $lastNote).TotalSeconds -ge 3) {
                    $lastNote = Get-Date
                    if ($total -gt 0) {
                        Write-Log ("  Downloaded {0:N1} MB of {1:N1} MB ({2}%)" -f ($got / 1MB), ($total / 1MB), [int](100 * $got / $total))
                    } else {
                        Write-Log ("  Downloaded {0:N1} MB so far" -f ($got / 1MB))
                    }
                }
            }
        } finally { $out.Close(); $in.Close() }
        Write-Log ("Download complete ({0:N1} MB)." -f ($got / 1MB))
    } finally { $resp.Close() }
}

function Invoke-RegistryUninstall {
    # Tiered fallback when winget cannot correlate an installed app
    # (CONFIRMED real case: VLC installed, detection positive, winget
    # said NO_APPLICATIONS_FOUND). Uses the app's OWN registered
    # uninstall command, most-authoritative first -- the same tiering
    # that proved itself in v1 (MXAdmin, OEM debloat):
    #   1. QuietUninstallString, verbatim -- it IS the registered silent
    #      command. EXCEPTION: recognized Inno uninstallers skip this
    #      (their quiet string is /SILENT, which shows a progress window)
    #      and take tier 3's /VERYSILENT instead.
    #   2. MSI product code -> msiexec /x (MSIRESTARTMANAGERCONTROL=
    #      Disable prevents the confirmed explorer-kill behavior).
    #   3. Inno-style unins*.exe -> documented Inno silent switches.
    #   4. Any other exe -> /S (NSIS convention; VLC's actual case).
    # Interactive mode skips the silent switches so the vendor UI shows.
    param([string]$DisplayNameLike, [bool]$Interactive)

    $entry = Get-ItemProperty `
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
        -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -like $DisplayNameLike -and $_.UninstallString } |
        Select-Object -First 1
    if (-not $entry) {
        Write-Log "No uninstall registry entry matches '$DisplayNameLike'." 'ERROR'
        return
    }
    Write-Log "Using the registered uninstaller for '$($entry.DisplayName)'."


    $exePath = $null; $exeArgs = $null
    # Inno Setup is recognized FIRST, ahead of QuietUninstallString: an
    # Inno app's registered quiet command uses /SILENT, which still shows
    # a progress window (CONFIRMED: VS Code's uninstall popped its status
    # window mid-run). Every Inno uninstaller supports /VERYSILENT, which
    # is fully invisible, so recognized Inno skips the quiet string and
    # falls through to the Inno tier below.
    $isInno = $false
    if ($entry.UninstallString -match '"?([^"]*\.exe)"?') {
        $isInno = ((Split-Path -Leaf $Matches[1]) -match '^unins\d{3}\.exe$')
    }
    $quiet = $entry.PSObject.Properties['QuietUninstallString']
    if (-not $Interactive -and -not $isInno -and $quiet -and $quiet.Value) {
        if ($quiet.Value -match '^"([^"]+)"\s*(.*)$') { $exePath = $Matches[1]; $exeArgs = $Matches[2] }
        elseif ($quiet.Value -match '^(\S+)\s*(.*)$')   { $exePath = $Matches[1]; $exeArgs = $Matches[2] }
    } elseif ($entry.UninstallString -match 'msiexec' -and $entry.UninstallString -match '\{[0-9A-Fa-f\-]+\}') {
        $exePath = 'msiexec.exe'
        $exeArgs = "/x $($Matches[0]) $(if (-not $Interactive) { '/qn ' })/norestart MSIRESTARTMANAGERCONTROL=Disable"
    } elseif ($entry.UninstallString -match '"?([^"]*\.exe)"?\s*(.*)$') {
        $exePath = $Matches[1]
        $baseArgs = $Matches[2].Trim()
        if (-not (Test-Path -LiteralPath $exePath)) {
            Write-Log "Registered uninstaller not found on disk: $exePath" 'ERROR'
            return
        }
        if ($Interactive) {
            $exeArgs = $baseArgs
        } elseif ((Split-Path -Leaf $exePath) -match '^unins\d{3}\.exe$') {
            # Inno Setup uninstallers are literally unins000.exe,
            # unins001.exe, ... -- matched precisely. (CONFIRMED BUG the
            # loose 'unins*' wildcard caused: VLC's NSIS uninstall.exe
            # ALSO starts with 'unins', got Inno switches it ignores, and
            # popped its language dialog instead of running silently.)
            $exeArgs = ($baseArgs + ' /VERYSILENT /NORESTART /SUPPRESSMSGBOXES').Trim()
        } else {
            # NSIS and most other setup engines: /S (VLC's actual case).
            $exeArgs = ($baseArgs + ' /S').Trim()
        }
    } else {
        Write-Log "Could not parse the registered uninstall string: $($entry.UninstallString)" 'ERROR'
        return
    }

    $code = Invoke-ProcessStep -FilePath $exePath -Arguments $exeArgs
    if ($null -ne $code) { Write-Log "Registered uninstaller exit code: $code" }
    # NOTE: Inno/NSIS uninstallers respawn from %TEMP% and the launched
    # process exits immediately -- completion is judged by the caller's
    # detection POLL, not by this exit code.
}

function Get-App {
    param([string]$Name)
    $script:AppManifest | Where-Object { $_.Name -eq $Name } | Select-Object -First 1
}

function Invoke-EngineSpec {
    # Executes one action spec (an Install/Uninstall
    # entry from the manifest). Infra errors are logged and simply fall
    # through -- Invoke-AppAction's detection-based verification is the
    # single arbiter of success, so these returns carry no verdict.
    param([hashtable]$App, [hashtable]$Spec, [string]$Action, [bool]$Interactive, [string]$Variant,
          [string]$TargetVersion, [string]$TargetId, [string]$ExpectVersion)

    switch ($Spec.Engine) {

        'Winget' {
            $script:LastWingetCode = $null
            $winget = Resolve-WinGet
            if (-not $winget) {
                $ctxNote = if (Test-IsSystem) { " (running as SYSTEM -- winget is frequently unavailable in this context; this app may need an MSI-based engine for Backstage use)" } else { "" }
                Write-Log "winget.exe could not be located$ctxNote." 'ERROR'
                return
            }
            if ($script:WingetSourceDead) {
                Write-Log "Skipping winget for this step: $($script:WingetDeadReason)" 'ERROR'
                $script:LastWingetCode = -1978335217
                return
            }
            if (-not $script:WingetVersionLogged) {
                $script:WingetVersionLogged = $true
                try {
                    $wgv = @(& $winget --version 2>$null) | Select-Object -First 1
                    if ($wgv) { Write-Log "winget client: $wgv" }
                } catch {}
            }
            $verb = switch ($Action) { 'Install' { 'install' } 'Repair' { 'install' } 'Update' { 'upgrade' } default { 'uninstall' } }
            $mode = if ($Interactive) { '--interactive' } else { '--silent' }
            # A spec's Id may be a scriptblock that picks the package at
            # run time (Node.js updates follow the installed major line).
            $wgId = if ($Spec.Id -is [scriptblock]) { [string](& $Spec.Id) } else { [string]$Spec.Id }
            if (-not $wgId) {
                Write-Log "The manifest gave no winget package id for this step." 'ERROR'
                $script:LastWingetCode = -1978335212
                return
            }
            # An update can name the exact version to go to (the tech
            # picked one from the row's dropdown), and the package id
            # that version is published under when it is not the app's
            # usual one (Node 24.x lives under OpenJS.NodeJS.24). No
            # target = the newest version of the usual package.
            if ($Action -eq 'Update' -and $TargetId) { $wgId = $TargetId }
            $wgArgs = @($verb, '--id', $wgId, '-e', $mode, '--accept-source-agreements', '--disable-interactivity')
            if ($Action -eq 'Update') {
                # --include-unknown: offer the upgrade even when winget
                # cannot read the installed version from ARP.
                $wgArgs += @('--accept-package-agreements', '--include-unknown')
                if ($TargetVersion) {
                    $wgArgs += @('--version', $TargetVersion)
                    Write-Log "Target version chosen by the tech: $TargetVersion (package $wgId)."
                }
            }
            if ($Action -in @('Install', 'Repair')) {
                $wgArgs += @('--accept-package-agreements', '--source', 'winget')
                if ($Action -eq 'Repair') {
                    # Without --force, winget sees the app is already
                    # installed and does nothing -- the whole point of a
                    # repair is to run the installer again anyway.
                    $wgArgs += '--force'
                }
                # Machine scope by default; a manifest entry can opt out
                # with MachineScope = $false. MSIX/Store-packaged apps
                # (e.g. Windows Terminal) have no machine-wide installer
                # -- winget errors with NO_APPLICABLE_INSTALLER if asked.
                if (-not ($Spec.ContainsKey('MachineScope') -and -not $Spec.MachineScope)) {
                    $wgArgs += @('--scope', 'machine')
                }
            }
            if ($Interactive) { $wgArgs = $wgArgs | Where-Object { $_ -ne '--disable-interactivity' } }
            $code = Invoke-ProcessStep -FilePath $winget -Arguments ($wgArgs -join ' ')
            if ($null -ne $code) { Write-Log "winget exit code: $code" }
            $hint = if ($null -ne $code) { Get-WingetErrorHint -Code $code } else { $null }
            if ($hint) { Write-Log "winget: $hint" 'WARN' }

            # 'No applicable update' normally just means the app is
            # current. But when the menu's own reading of winget's
            # published index says a newer version exists, winget is the
            # one that is behind (CONFIRMED on WSWA1ITG070: Acrobat
            # Reader and Node.js both answered 'no available upgrade'
            # with a newer version published, and the run reported
            # success). Its local copy of the index is the usual
            # suspect, so: refresh the source and ask again; if it still
            # says no, install the package over the top.
            if ($Action -eq 'Update' -and $code -eq -1978335189) {
                $haveNow = $null
                try { Update-ArpCache; $haveNow = Get-AppInstalledVersion -App $App } catch {}
                $behind = [bool]($ExpectVersion -and $haveNow -and ((Compare-VersionLoose $haveNow $ExpectVersion) -lt 0))
                if (-not $behind) {
                    Write-Log "Already up to date -- winget has no newer version."
                } else {
                    Write-Log "winget says there is nothing newer, but version $ExpectVersion is published and $haveNow is installed -- this winget's copy of the package index is behind." 'WARN'
                    # Evidence for the log: the index package this
                    # account has (its version number is its build date).
                    try {
                        $srcPkg = Get-AppxPackage -Name 'Microsoft.Winget.Source' -ErrorAction SilentlyContinue | Sort-Object { [version]$_.Version } | Select-Object -Last 1
                        if ($srcPkg) { Write-Log "winget's index package for this account: Microsoft.Winget.Source $($srcPkg.Version) (the number is its build date, yyyy.mmdd)." }
                        else { Write-Log "No Microsoft.Winget.Source index package is registered for this account." 'WARN' }
                    } catch {}
                    Write-Log "Refreshing winget's sources and asking again."
                    $suCode = Invoke-ProcessStep -FilePath $winget -Arguments 'source update --disable-interactivity'
                    if ($null -ne $suCode -and $suCode -ne 0) { Write-Log "winget source update exit code: $suCode" 'WARN' }
                    $code = Invoke-ProcessStep -FilePath $winget -Arguments ($wgArgs -join ' ')
                    if ($null -ne $code) { Write-Log "winget exit code: $code" }
                    if ($code -eq -1978335189) {
                        # winget still cannot see the version. Hand it
                        # that version's own catalog entry instead of
                        # relying on its index: same engine, same
                        # installer, same hash check.
                        $wantVer = if ($TargetVersion) { $TargetVersion } else { $ExpectVersion }
                        Write-Log "winget still offers no upgrade. Giving it the catalog entry for $wgId $wantVer directly." 'WARN'
                        $code = Invoke-WingetFromCatalog -Winget $winget -Id $wgId -Version $wantVer -Mode $mode -Interactive $Interactive -MachineScope (-not ($Spec.ContainsKey('MachineScope') -and -not $Spec.MachineScope))
                    }
                    $hint = if ($null -ne $code) { Get-WingetErrorHint -Code $code } else { $null }
                    if ($hint) { Write-Log "winget: $hint" 'WARN' }
                }
            }

            # Source-problem auto-recovery, an escalation ladder
            # (CONFIRMED real cases: a VLC install failed with 0x8A15000F
            # that a source update fixed; WSWA1ITG070's winget is broken
            # machine-wide and needs the full reset):
            #   1. 'winget source update' + retry.
            #   2. Still a source error: 'winget source reset --force'
            #      (restores the default sources) + one more retry.
            #   3. STILL a source error: winget is dead on this machine
            #      -- flag it so every later winget step this run skips
            #      straight to a clear failure instead of retrying.
            if ($code -in $script:WingetSourceErrorCodes -and -not (Test-IsSystem)) {
                # Before climbing any repair rung: a source error on an
                # account that is NOT the console user has a known cause
                # the rungs below cannot fix. winget's source data is a
                # per-user MSIX, and on WSWA1ITG070 Windows refused to
                # register it for the elevation-only admin account (AppX
                # error 0x80073D19 'user was logged off', seen in the
                # AppxDeploymentServer log) -- every rung failed.
                # What fixed it: signing in to the machine as that
                # account ONCE. After that winget worked for it from an
                # elevated prompt with no session of its own, across a
                # reboot, and its source kept refreshing (confirmed a
                # week later). So the advice is one sign-in, not a
                # standing limitation.
                $who = [Security.Principal.WindowsIdentity]::GetCurrent().Name
                $console = Get-InteractiveUser
                if ($console -and $who -and ($console -ne $who)) {
                    $script:WingetSourceDead = $true
                    $script:WingetDeadReason = "winget's source data is not usable for '$who' on this machine, and that account is not the signed-in user ('$console'). This has been seen when the account has never signed in to the machine: Windows will not set up winget's per-user data for it. Fix: sign in to this machine as $who once (Switch User is enough), then rerun -- after that one sign-in, winget keeps working for it from an elevated prompt. The non-winget install methods (MSI/ODT/share-based apps) are unaffected."
                    Write-Log $script:WingetDeadReason 'ERROR'
                    $script:LastWingetCode = $code
                    return
                }
            }

            if ($code -in $script:WingetSourceErrorCodes) {
                Write-Log "winget's source looks stale or broken -- running 'winget source update' and retrying once." 'WARN'
                [void](Invoke-ProcessStep -FilePath $winget -Arguments 'source update --disable-interactivity')
                $code = Invoke-ProcessStep -FilePath $winget -Arguments ($wgArgs -join ' ')
                if ($null -ne $code) { Write-Log "winget retry exit code: $code" }
                $hint = if ($null -ne $code) { Get-WingetErrorHint -Code $code } else { $null }
                if ($hint) { Write-Log "winget: $hint" 'WARN' }

                if ($code -in $script:WingetSourceErrorCodes) {
                    Write-Log "The source update did not help -- resetting winget's sources to the defaults (winget source reset --force) and retrying once more." 'WARN'
                    [void](Invoke-ProcessStep -FilePath $winget -Arguments 'source reset --force --disable-interactivity')
                    [void](Invoke-ProcessStep -FilePath $winget -Arguments 'source update --disable-interactivity')
                    $code = Invoke-ProcessStep -FilePath $winget -Arguments ($wgArgs -join ' ')
                    if ($null -ne $code) { Write-Log "winget post-reset exit code: $code" }
                    $hint = if ($null -ne $code) { Get-WingetErrorHint -Code $code } else { $null }
                    if ($hint) { Write-Log "winget: $hint" 'WARN' }
                    if ($code -in $script:WingetSourceErrorCodes) {
                        # Rung 3: the reset rewrote the source LIST, but
                        # the source's cached DATA survives a reset (and
                        # even a client reinstall) -- purge it so winget
                        # re-downloads the source from scratch.
                        Write-Log "The source reset did not help -- the cached source data itself is likely corrupted (a reset rewrites the list, not the data)." 'WARN'
                        Clear-WingetSourceCache
                        [void](Invoke-ProcessStep -FilePath $winget -Arguments 'source update --disable-interactivity')
                        $code = Invoke-ProcessStep -FilePath $winget -Arguments ($wgArgs -join ' ')
                        if ($null -ne $code) { Write-Log "winget post-cache-purge exit code: $code" }
                        $hint = if ($null -ne $code) { Get-WingetErrorHint -Code $code } else { $null }
                        if ($hint) { Write-Log "winget: $hint" 'WARN' }

                        if ($code -in $script:WingetSourceErrorCodes) {
                            # Rung 4: update the winget CLIENT itself and
                            # retry one last time (skipped automatically
                            # when Microsoft is serving the version that
                            # is already installed).
                            Write-Log "The cache purge did not help either -- checking whether the winget client itself can be updated." 'WARN'
                            $fixedByPkgReset = $false
                            $curVer = $null
                            try { $curVer = @(& $winget --version 2>$null) | Select-Object -First 1 } catch {}
                            if (Repair-WingetClient -InstalledVersion ([string]$curVer)) {
                                $winget = Resolve-WinGet
                                if ($winget) {
                                    try {
                                        $wgv = @(& $winget --version 2>$null) | Select-Object -First 1
                                        if ($wgv) { Write-Log "winget client is now: $wgv" }
                                    } catch {}
                                    [void](Invoke-ProcessStep -FilePath $winget -Arguments 'source update --disable-interactivity')
                                    $code = Invoke-ProcessStep -FilePath $winget -Arguments ($wgArgs -join ' ')
                                    if ($null -ne $code) { Write-Log "winget post-client-update exit code: $code" }
                                    $hint = if ($null -ne $code) { Get-WingetErrorHint -Code $code } else { $null }
                                    if ($hint) { Write-Log "winget: $hint" 'WARN' }
                                } else {
                                    Write-Log "winget.exe could not be located after the client update." 'ERROR'
                                }
                            }
                            if ($code -in $script:WingetSourceErrorCodes -and -not (Test-IsSystem) -and (Get-Command Reset-AppxPackage -ErrorAction SilentlyContinue)) {
                                # Rung 5: reset the App Installer PACKAGE
                                # itself -- the programmatic equivalent of
                                # Settings > Apps > App Installer > Reset.
                                # Its data folders persist across client
                                # reinstalls, so broken state (or broken
                                # permissions) there survives every rung
                                # above; this rebuilds them from scratch.
                                Write-Log "One more rung: resetting the App Installer package (same as Settings > Apps > App Installer > Reset -- rebuilds its data folders and their permissions from scratch)." 'WARN'
                                try {
                                    $dai = Get-AppxPackage -Name 'Microsoft.DesktopAppInstaller' -ErrorAction Stop | Select-Object -First 1
                                    if ($dai) {
                                        Reset-AppxPackage -Package $dai.PackageFullName -ErrorAction Stop
                                        Start-Sleep -Seconds 2
                                        $winget = Resolve-WinGet
                                        if ($winget) {
                                            [void](Invoke-ProcessStep -FilePath $winget -Arguments 'source update --disable-interactivity')
                                            $code = Invoke-ProcessStep -FilePath $winget -Arguments ($wgArgs -join ' ')
                                            if ($null -ne $code) { Write-Log "winget post-package-reset exit code: $code" }
                                            $hint = if ($null -ne $code) { Get-WingetErrorHint -Code $code } else { $null }
                                            if ($hint) { Write-Log "winget: $hint" 'WARN' }
                                        }
                                    }
                                } catch {
                                    Write-Log "Reset-AppxPackage failed: $($_.Exception.Message)" 'WARN'
                                }
                                if ($code -notin $script:WingetSourceErrorCodes) {
                                    $fixedByPkgReset = $true
                                    Write-Log "Resetting the App Installer package fixed winget on this machine." 'SUCCESS'
                                }
                            }
                            if ($code -in $script:WingetSourceErrorCodes) {
                                $script:WingetSourceDead = $true
                                Write-Log "winget is broken machine-wide on this computer -- every self-heal rung failed (source reset, cache purge, client update check, package reset where available). The remaining winget steps in this run will be skipped. Checking what winget's CDN actually serves this machine, to pin down the root cause:" 'ERROR'
                                Test-WingetCdn
                            } elseif (-not $fixedByPkgReset) {
                                Write-Log "winget is healthy again after updating its client." 'SUCCESS'
                            }
                        } else {
                            Write-Log "Purging the cached source data fixed winget on this machine." 'SUCCESS'
                        }
                    } else {
                        Write-Log "The source reset fixed winget on this machine." 'SUCCESS'
                    }
                }
            }

            # 'winget upgrade' can only update what winget manages to
            # CORRELATE with the package id, and that matching is not
            # reliable: several ids can share one installer (CONFIRMED on
            # WSWA1ITG070: Node.js 24 is plainly installed, yet 'upgrade
            # --id OpenJS.NodeJS.LTS' answered 'No installed package
            # found' -- the same Node build is also published under the
            # OpenJS.NodeJS and versioned ids, and winget filed the
            # installed copy under one of those). This tool's own
            # detection already proved the app is installed (an Update
            # step is skipped otherwise), so do what the update means:
            # install the current version of the SAME package over the
            # top. Same engine, same source, same package -- only the
            # verb differs.
            if ($Action -eq 'Update' -and $code -eq -1978335212) {
                Write-Log "winget could not match the installed copy to '$wgId' (several package ids can share one installer). Installing the current version of that package over the top instead." 'WARN'
                $otArgs = @('install', '--id', $wgId, '-e', $mode, '--accept-source-agreements', '--accept-package-agreements', '--source', 'winget')
                if (-not $Interactive) { $otArgs += '--disable-interactivity' }
                if ($TargetVersion) { $otArgs += @('--version', $TargetVersion) }
                if (-not ($Spec.ContainsKey('MachineScope') -and -not $Spec.MachineScope)) {
                    $otArgs += @('--scope', 'machine')
                }
                $code = Invoke-ProcessStep -FilePath $winget -Arguments ($otArgs -join ' ')
                if ($null -ne $code) { Write-Log "winget install exit code: $code" }
                $hint = if ($null -ne $code) { Get-WingetErrorHint -Code $code } else { $null }
                if ($hint) { Write-Log "winget: $hint" 'WARN' }
            }
            $script:LastWingetCode = $code

        }

        'Msi' {
            if (-not (Test-Path $StageRoot)) { New-Item -Path $StageRoot -ItemType Directory -Force | Out-Null }
            $localMsi = Join-Path $StageRoot (Split-Path $Spec.Url -Leaf)
            try {
                Invoke-LoggedDownload -Url $Spec.Url -OutFile $localMsi
            } catch {
                Write-Log "Download failed: $($_.Exception.Message)" 'ERROR'
                return
            }
            $quiet = if ($Interactive) { '' } else { '/qn ' }
            $props = if ($Spec.Properties) { ' ' + $Spec.Properties } else { '' }
            $code = Invoke-ProcessStep -FilePath 'msiexec.exe' -Arguments "/i `"$localMsi`" $quiet/norestart$props"
            if ($null -ne $code) { Write-Log "msiexec exit code: $code" }
        }

        'MsiRegistry' {
            # Two modes: an exact ProductCode (for apps whose DisplayName
            # collides with a sibling -- Acrobat Pro vs Reader both show
            # 'Adobe Acrobat (64-bit)'), or a DisplayNameLike lookup that
            # extracts whatever GUID is currently registered.
            $guid = $null
            if ($Spec.ProductCode) {
                foreach ($hive in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
                                    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')) {
                    if (Test-Path "$hive\$($Spec.ProductCode)") { $guid = $Spec.ProductCode; break }
                }
                if (-not $guid) {
                    Write-Log "Product code $($Spec.ProductCode) is not registered on this machine." 'ERROR'
                    return
                }
            } else {
                # Filter for the entry whose UninstallString actually
                # carries an MSI product code -- vendors can register the
                # same DisplayName twice (CONFIRMED: Cisco Secure Client
                # registers a non-MSI entry first, and taking First 1
                # before checking for a GUID failed the uninstall).
                $entry = Get-ItemProperty `
                    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                    -ErrorAction SilentlyContinue |
                    Where-Object { $_.DisplayName -like $Spec.DisplayNameLike -and $_.UninstallString -match '\{[0-9A-Fa-f\-]+\}' } |
                    Select-Object -First 1
                if (-not $entry) {
                    Write-Log "No MSI-registered entry matching '$($Spec.DisplayNameLike)' was found." 'ERROR'
                    return
                }
                $null = $entry.UninstallString -match '\{[0-9A-Fa-f\-]+\}'   # re-match: Where-Object left `$Matches on its LAST evaluation
                $guid = $Matches[0]
            }
            $quiet = if ($Interactive) { '' } else { '/qn ' }
            $code = Invoke-ProcessStep -FilePath 'msiexec.exe' -Arguments "/x $guid $quiet/norestart MSIRESTARTMANAGERCONTROL=Disable"
            if ($null -ne $code) { Write-Log "msiexec exit code: $code" }
        }

        'Odt' {
            # Office Deployment Tool (Click-to-Run) products: Office,
            # Project, Visio, Outlook. setup.exe comes from the private
            # share (v1-proven paths); the config XML is GENERATED here,
            # minimal on purpose -- two v1 lessons baked in: request ONLY
            # the one product (the share's own config bundled Office +
            # Project + Visio together), and pin Language to en-us (no
            # <Language> made ODT install a pack for EVERY configured
            # keyboard/display language). Content pulls from Microsoft's
            # CDN -- 10-20+ minutes is normal.
            if (-not $Spec.ProductId) {
                Write-Log "The 'Odt' engine needs a ProductId ($($App.Name))." 'ERROR'
                return
            }
            if (-not (Test-Path $StageRoot)) { New-Item -Path $StageRoot -ItemType Directory -Force | Out-Null }
            $setup = Join-Path $StageRoot 'odt-setup.exe'
            # Uninstalls reuse the locally cached setup.exe from an
            # earlier install, so REMOVING an Office product needs no
            # share access (and no credentials). Installs always refresh
            # the cache from the share, keeping the ODT current.
            if ($Action -eq 'Uninstall' -and (Test-Path -LiteralPath $setup)) {
                Write-Log "Using the locally cached ODT setup.exe -- no share access needed for removals."
            } else {
                $shares = @(
                    '\\svazdfs001\systems$\Software\Microsoft\Office\MSOffice',
                    '\\10.1.0.5\systems$\Software\Microsoft\Office\MSOffice'
                )
                $src = $null
                foreach ($s in $shares) {
                    if (Test-Path (Join-Path $s 'setup.exe') -ErrorAction SilentlyContinue) { $src = $s; break }
                }
                if (-not $src) {
                    Write-Log "Could not reach the Office Deployment Tool setup.exe on the share. Checked: $($shares -join ', ')" 'ERROR'
                    return
                }
                Write-Log "Found ODT setup.exe at: $src"
                try {
                    Copy-Item -LiteralPath (Join-Path $src 'setup.exe') -Destination $setup -Force
                } catch {
                    Write-Log "Failed to stage setup.exe: $($_.Exception.Message)" 'ERROR'
                    return
                }
            }
            $disp = if ($Interactive) { 'Full' } else { 'None' }
            if ($Action -eq 'Uninstall') {
                # Product-specific <Remove> on purpose: Remove All would
                # take Project/Visio/other C2R products down with it.
                $cfg = @(
                    '<Configuration>',
                    ('  <Remove>'),
                    ('    <Product ID="{0}" />' -f $Spec.ProductId),
                    ('  </Remove>'),
                    ('  <Display Level="{0}" AcceptEULA="TRUE" />' -f $disp),
                    '</Configuration>'
                ) -join "`r`n"
            } else {
                $chan = if ($Spec.Channel) { ' Channel="{0}"' -f $Spec.Channel } else { '' }
                $cfg = @(
                    '<Configuration>',
                    ('  <Add OfficeClientEdition="64"{0}>' -f $chan),
                    ('    <Product ID="{0}">' -f $Spec.ProductId),
                    ('      <Language ID="en-us" />'),
                    ('    </Product>'),
                    ('  </Add>'),
                    ('  <Display Level="{0}" AcceptEULA="TRUE" />' -f $disp),
                    '</Configuration>'
                ) -join "`r`n"
            }
            $cfgPath = Join-Path $StageRoot ('odt-{0}-{1}.xml' -f $Spec.ProductId, $Action.ToLower())
            Set-Content -LiteralPath $cfgPath -Value $cfg -Encoding UTF8
            Write-Log "ODT $Action of $($Spec.ProductId) -- content comes from Microsoft's CDN; 10-20+ minutes is normal for installs."

            # Heartbeat: ODT prints NOTHING, but Click-to-Run's on-disk
            # footprint grows the whole time it is genuinely working --
            # so report that every 30s, and call out stalls loudly
            # (CONFIRMED need: an install sat 14 silent minutes blocked
            # on a stuck previous C2R scenario; a reboot clears that).
            $hb = @{ LastMB = -1; StillSince = $null }
            $probe = {
                $mb = [long]0
                foreach ($p in @("$env:ProgramData\Microsoft\ClickToRun", (Join-Path $env:ProgramFiles 'Microsoft Office'))) {
                    if (Test-Path -LiteralPath $p) {
                        $sum = (Get-ChildItem -LiteralPath $p -Recurse -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum
                        if ($sum) { $mb += [long]($sum / 1MB) }
                    }
                }
                if ($mb -ne $hb.LastMB) {
                    Write-Log ("Click-to-Run is working: {0:N0} MB on disk so far..." -f $mb)
                    $hb.LastMB = $mb
                    $hb.StillSince = $null
                } else {
                    if (-not $hb.StillSince) { $hb.StillSince = Get-Date }
                    $stuck = [int]((Get-Date) - $hb.StillSince).TotalSeconds
                    if ($stuck -ge 120) {
                        Write-Log ("No Click-to-Run disk progress for {0}s -- it may be waiting on a stuck previous scenario (a leftover OfficeClickToRun.exe from a cancelled run holds the lock). Cancelling this step and REBOOTING the machine clears that state." -f $stuck) 'WARN'
                        $hb.StillSince = Get-Date   # re-warn every ~2 minutes, not every probe
                    }
                }
            }

            $code = Invoke-ProcessStep -FilePath $setup -Arguments "/configure `"$cfgPath`"" -TimeoutSeconds 5400 -ProgressProbe $probe
            if ($null -ne $code) { Write-Log "ODT setup.exe exit code: $code" }
        }

        'Registry' {
            # Uninstall through the app's own registered uninstaller
            # (tiered: QuietUninstallString -> MSI -> Inno -> NSIS /S),
            # no winget involved. Use this when winget's uninstall of a
            # package is broken (CONFIRMED: winget's 'silent' VLC
            # uninstall pops the NSIS 'Installer Language' dialog and
            # removes nothing; the registered uninstall.exe /S works).
            if ($Action -ne 'Uninstall') {
                Write-Log "The 'Registry' engine only supports uninstalls ($($App.Name))." 'ERROR'
                return
            }
            if (-not $Spec.DisplayNameLike) {
                Write-Log "The 'Registry' engine needs a DisplayNameLike ($($App.Name))." 'ERROR'
                return
            }
            Invoke-RegistryUninstall -DisplayNameLike $Spec.DisplayNameLike -Interactive $Interactive
        }

        'Custom' {
            $context = @{
                Interactive = $Interactive
                StageDir    = $StageRoot
                Log         = ${function:Write-Log}
                Variant     = $Variant
                Action      = $Action   # 'Repair' re-runs an Install script; scripts may branch on this if they ever need to
                Version     = $TargetVersion   # the exact version the tech picked for an update, or '' for the newest
            }
            try { & $Spec.Script $context } catch {
                Write-Log "Custom action threw: $($_.Exception.Message)" 'ERROR'
            }
        }

        default {
            Write-Log "Unknown engine '$($Spec.Engine)' for $($App.Name)." 'ERROR'
        }
    }
}

function Invoke-AppAction {
    # Returns $true on success. Detection (not any exit code) decides.
    param([hashtable]$App, [string]$Action, [bool]$Interactive, [string]$Variant,
          [string]$TargetVersion, [string]$TargetId, [string]$ExpectVersion)

    $spec = if ($Action -eq 'Update') {
        # An explicit Update spec wins; otherwise a Winget-installed app
        # updates through winget upgrade with its install Id. Anything
        # else is not update-managed (the UI filters those out already).
        if ($App.ContainsKey('Update')) { $App.Update }
        elseif ($App.Install -and $App.Install.Engine -eq 'Winget') {
            # Carry the install spec's scope choice: the update may have
            # to fall back to an over-the-top install (see the Winget
            # engine), which must not ask for machine scope on a package
            # that has no machine-wide installer.
            $derived = @{ Engine = 'Winget'; Id = $App.Install.Id }
            if ($App.Install.ContainsKey('MachineScope')) { $derived.MachineScope = $App.Install.MachineScope }
            $derived
        }
        else { $null }
    } elseif ($Action -eq 'Repair') {
        # Repair = re-run the app's INSTALL method over the existing
        # install, skipping the already-installed shortcut. Reinstalling
        # over the top is the standard repair for MSI-based installers;
        # winget gets --force; ODT re-running its Add config makes
        # Click-to-Run restore itself. An explicit Repair spec in the
        # manifest wins if an app ever needs something different.
        if ($App.ContainsKey('Repair')) { $App.Repair } else { $App.Install }
    } else { $App[$Action] }
    if (-not $spec) {
        Write-Log "$($App.Name) has no $Action action defined in the manifest." 'ERROR'
        return $false
    }

    # For an update, read the installed version before and after: the
    # log then says what actually changed instead of leaving the tech
    # to infer it from winget's output.
    $verBefore = $null
    if ($Action -eq 'Update') {
        try { Update-ArpCache; $verBefore = Get-AppInstalledVersion -App $App } catch {}
        if ($verBefore) { Write-Log "Installed version before the update: $verBefore" }
    }

    Invoke-EngineSpec -App $App -Spec $spec -Action $Action -Interactive $Interactive -Variant $Variant -TargetVersion $TargetVersion -TargetId $TargetId -ExpectVersion $ExpectVersion

    $verAfter = $null
    if ($Action -eq 'Update') {
        try { Update-ArpCache; $verAfter = Get-AppInstalledVersion -App $App } catch {}
        if ($verBefore -and $verAfter) {
            if ($verAfter -ne $verBefore) {
                Write-Log "Version changed: $verBefore -> $verAfter" 'SUCCESS'
            } else {
                Write-Log "Version is unchanged at $verAfter (nothing newer was applied, or the installer is still finishing)."
            }
        }
    }

    # UPDATE needs more than the presence check below: detection can only
    # see 'still installed', which is true whether or not an update
    # happened, so a winget-level failure that never ran any installer
    # must fail the step on its exit code (confirmed on WSWA1ITG070: a
    # fully broken winget produced an all-green 12-app update run).
    # Install/Uninstall stay detection-judged -- there the world visibly
    # changes, and installer exit codes lie (Logi's 1008-on-success).
    if ($Action -eq 'Update' -and $spec.Engine -eq 'Winget' -and $script:LastWingetCode -in $script:WingetNothingRanCodes) {
        Write-Log "$($App.Name) Update FAILED: winget could not check or apply the update at all (see above) -- the app was left untouched, not updated." 'ERROR'
        return $false
    }

    # Same reasoning for a busy Windows Installer: the update or repair
    # never ran, and 'still installed' would wrongly pass it.
    if ($Action -in @('Update', 'Repair') -and $script:InstallerBusy) {
        Write-Log "$($App.Name) $Action did not run: Windows Installer was busy with another installation -- the app was left as it was." 'ERROR'
        return $false
    }

    # And for an update that was expected to move the version (the menu
    # showed a newer one, or the tech picked one): 'still installed' is
    # not success if the version never changed (CONFIRMED: three updates
    # that did nothing were all reported as succeeded).
    if ($Action -eq 'Update' -and $ExpectVersion -and $verAfter -and ((Compare-VersionLoose $verAfter $ExpectVersion) -lt 0)) {
        if ($verAfter -eq $verBefore) {
            Write-Log "$($App.Name) Update FAILED: it is still at $verAfter -- version $ExpectVersion is available but was not applied (see above for why)." 'ERROR'
            return $false
        }
        Write-Log "$($App.Name) moved to $verAfter, short of the expected $ExpectVersion." 'WARN'
    }

    if ($Action -in @('Uninstall', 'Update', 'Repair')) { Restore-ExplorerIfKilled }

    # --- Verification: detection is the ground truth ---
    $nowPresent = [bool](& $App.Detect)
    $wantPresent = ($Action -ne 'Uninstall')   # Install and Update both want it present
    if ($Action -eq 'Uninstall' -and $nowPresent) {
        # Inno/NSIS uninstallers respawn themselves from %TEMP% so the
        # process we launched exits long before the uninstall finishes
        # (CONFIRMED: VLC's launched process exits in ~2s; the real
        # uninstall can take minutes). Poll detection instead of failing
        # on a single early check.
        Write-Log "Still detected after the uninstall command returned -- a respawned uninstaller may still be working. Waiting up to 120s..." 'WARN'
        $deadline = (Get-Date).AddSeconds(120)
        while ($nowPresent -and (Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 5
            $nowPresent = [bool](& $App.Detect)
        }
    }
    if ($nowPresent -eq $wantPresent) {
        $restartNote = if ($script:RestartNeeded -and $Action -ne 'Uninstall') { ' RESTART NEEDED to finish it.' } elseif ($script:RestartNeeded) { ' RESTART NEEDED to finish the removal.' } else { '' }
        Write-Log "$($App.Name) ${Action}: verified by detection.$restartNote" 'SUCCESS'
        return $true
    } else {
        $why = switch ($Action) {
            'Install'   { 'the app is still NOT installed after the install attempt above' }
            'Update'    { 'the app is NO LONGER detected after the update attempt above (the update may have removed or broken it)' }
            'Repair'    { 'the app is NO LONGER detected after the repair attempt above (the repair may have removed or broken it)' }
            default     { 'the app is STILL installed after the uninstall attempt above' }
        }
        Write-Log "$($App.Name) ${Action} FAILED: $why -- detection is the ground truth here, whatever the exit codes said." 'ERROR'
        return $false
    }
}

# =============================== Main ===============================
. $ManifestPath

if ($CleanupApp) {
    # Cancel sweep: the UI killed an in-flight step's process tree and
    # asked for a best-effort tidy-up of that one app. An MSI that was
    # killed mid-install already rolled back on its own; this catches
    # the rest. Never fatal.
    Write-Log "--- Cancel sweep for '$CleanupApp' (best effort) ---" 'WARN'
    $app = Get-App -Name $CleanupApp
    if ($app) {
        if ($CleanupAction -eq 'Install') {
            # A cancelled UPDATE or REPAIR cannot be undone -- repair by
            # reinstall. For an Office product, stop Click-to-Run's
            # in-flight scenario FIRST: the service keeps working after
            # setup.exe dies, and a leftover scenario lock would make the
            # reinstall below wait forever.
            if ($app.Install -is [hashtable] -and $app.Install.Engine -eq 'Odt') {
                Write-Log "Stopping the Office Click-to-Run service's in-flight work before the repair reinstall..." 'WARN'
                try { Stop-Service -Name 'ClickToRunSvc' -Force -ErrorAction SilentlyContinue } catch {}
                foreach ($pname in @('OfficeClickToRun', 'OfficeC2RClient')) {
                    Get-Process -Name $pname -ErrorAction SilentlyContinue | ForEach-Object {
                        try { & taskkill.exe /PID $_.Id /T /F 2>$null | Out-Null } catch {}
                    }
                }
                Start-Sleep -Seconds 3
            }
            if (& $app.Detect) {
                Write-Log "'$CleanupApp' is still detected after the interrupted update/repair -- re-running its installer to make sure it is healthy."
            } else {
                Write-Log "'$CleanupApp' is missing after the interrupted update/repair -- reinstalling it." 'WARN'
            }
            [void](Invoke-AppAction -App $app -Action 'Install' -Interactive:$false)
        } elseif ($app.Uninstall -is [hashtable] -and $app.Uninstall.Engine -eq 'Odt') {
            # ODT apps get the service stop UNCONDITIONALLY, before any
            # detection check: killing ODT's setup.exe does NOT stop an
            # Office install -- the Click-to-Run SERVICE does the real
            # work -- and early in an install NOTHING is registered yet,
            # so a detect-first sweep says "nothing to sweep" while the
            # service quietly finishes the install (CONFIRMED twice: both
            # cancelled Office installs completed anyway).
            Write-Log "Stopping the Office Click-to-Run service's in-flight work..." 'WARN'
            try { Stop-Service -Name 'ClickToRunSvc' -Force -ErrorAction SilentlyContinue } catch {}
            foreach ($pname in @('OfficeClickToRun', 'OfficeC2RClient')) {
                Get-Process -Name $pname -ErrorAction SilentlyContinue | ForEach-Object {
                    try { & taskkill.exe /PID $_.Id /T /F 2>$null | Out-Null } catch {}
                }
            }
            Start-Sleep -Seconds 3
            if (& $app.Detect) {
                [void](Invoke-AppAction -App $app -Action 'Uninstall' -Interactive:$false)
            } else {
                Write-Log "The in-flight Click-to-Run install was stopped before it registered anything. If '$CleanupApp' still appears in Programs and Features later, the service resumed it -- run its uninstall from the menu." 'WARN'
            }
        } elseif (-not (& $app.Detect)) {
            Write-Log "'$CleanupApp' is not detected as installed -- nothing to sweep (an interrupted MSI rolls itself back)." 'SUCCESS'
        } else {
            [void](Invoke-AppAction -App $app -Action 'Uninstall' -Interactive:$false)
        }
    } else {
        Write-Log "'$CleanupApp' not found in the manifest." 'ERROR'
    }
    Write-Machine "::DONE::0"
    exit 0
}

$job = Get-Content -LiteralPath $JobFile -Raw | ConvertFrom-Json
$steps = @($job.Steps)
$interactive = [bool]$job.Interactive

Write-Log "=== AppsDeploy run starting on $env:COMPUTERNAME as $([Security.Principal.WindowsIdentity]::GetCurrent().Name) ==="
Write-Log ("Plan: " + (($steps | ForEach-Object { "$($_.Action) $($_.Name)$(if ($_.Version) { ' to ' + $_.Version })$(if ($_.Interactive) { ' (interactive)' })" }) -join '; '))
if ($interactive) { Write-Log "Interactive mode is ON for the whole job -- installer UIs will be shown instead of running silently." 'WARN' }

$anyFailed = $false
$restartApps = @()
$i = 0
foreach ($step in $steps) {
    $i++
    $app = Get-App -Name $step.Name
    # A step may name an alternate install method (chosen on the app's
    # row). From here on the app is seen as that method defines it.
    if ($step.Method) {
        Set-AppMethodChoice -Name $step.Name -Method ([string]$step.Method)
        $app = Get-AppEffective $app
    }
    Write-Machine "::STEP::$i/$($steps.Count)::$($step.Name)::$($step.Action)"
    Write-Log ""
    Write-Log "--- $($step.Name) ($i of $($steps.Count)): $($step.Action) ---"

    if (-not $app) {
        Write-Log "'$($step.Name)' is not in the manifest -- skipping." 'ERROR'
        Write-Machine "::RESULT::$($step.Name)::FAILED"
        $anyFailed = $true
        continue
    }

    # Desired-state pre-check: the world may have changed since the scan.
    $present = [bool](& $app.Detect)
    if ($step.Action -eq 'Install' -and $present) {
        Write-Log "$($app.Name) is already installed -- nothing to do." 'SUCCESS'
        Write-Machine "::RESULT::$($step.Name)::OK"
        continue
    }
    if ($step.Action -eq 'Uninstall' -and -not $present) {
        Write-Log "$($app.Name) is not installed -- nothing to do." 'SUCCESS'
        Write-Machine "::RESULT::$($step.Name)::OK"
        continue
    }
    if ($step.Action -eq 'Update' -and -not $present) {
        Write-Log "$($app.Name) is not installed -- nothing to update." 'SUCCESS'
        Write-Machine "::RESULT::$($step.Name)::OK"
        continue
    }
    if ($step.Action -eq 'Repair' -and -not $present) {
        # A repair deliberately has NO already-in-desired-state skip --
        # running the installer again is the whole point. If the app
        # vanished since the scan, the repair simply installs it fresh.
        Write-Log "$($app.Name) is not currently detected -- the repair will install it fresh." 'WARN'
    }

    # Interactivity is per step (the GUI row's wrench); the job-wide
    # flag still wins when set.
    $stepInteractive = $interactive -or [bool]$step.Interactive
    if ($stepInteractive -and -not $interactive) {
        Write-Log "This step runs INTERACTIVE -- the vendor's own installer window will be shown." 'WARN'
    }
    # A step that fails because Windows Installer was busy with another
    # installation is offered again rather than just failed: the tech
    # answers when the other install is done. An unanswered prompt
    # retries once on its own; a second busy failure after that ends it.
    if ($app.ContainsKey('__Effective')) { Write-Log "Install method: $($app['__Effective']) (chosen in the menu; the default is '$($app.MethodName)')." }
    $autoRetried = $false
    while ($true) {
        $script:InstallerBusy = $false
        $script:RestartNeeded = $false
        $ok = Invoke-AppAction -App $app -Action $step.Action -Interactive:$stepInteractive -Variant ([string]$step.Variant) -TargetVersion ([string]$step.Version) -TargetId ([string]$step.VersionId) -ExpectVersion ([string]$step.Expect)
        if ($ok -or -not $script:InstallerBusy) { break }
        if ($autoRetried) {
            Write-Log "Windows Installer was still busy on the unattended retry -- leaving $($app.Name) as failed. Run it again from the menu once the other installation is done." 'ERROR'
            break
        }
        $answer = Request-BusyRetry -AppName $step.Name -Action $step.Action
        if ($answer -eq 'NO') {
            Write-Log "Not trying $($app.Name) again (answered No)." 'WARN'
            break
        }
        if ($answer -eq 'AUTO') {
            $autoRetried = $true
            Write-Log "No answer in 10 minutes -- trying $($app.Name) again once." 'WARN'
        } else {
            Write-Log "Trying $($app.Name) again (answered Yes)."
        }
        Write-Machine "::STEP::$i/$($steps.Count)::$($step.Name)::$($step.Action)"
    }
    if ($ok -and $script:RestartNeeded) { $restartApps += $step.Name }
    Write-Machine "::RESULT::$($step.Name)::$(if ($ok) { 'OK' } else { 'FAILED' })"
    if (-not $ok) { $anyFailed = $true }
}

Write-Log ""
Write-Log "=== Run complete. $(if ($anyFailed) { 'One or more steps FAILED -- see above.' } else { 'All steps succeeded.' }) ===" $(if ($anyFailed) { 'ERROR' } else { 'SUCCESS' })
if ($restartApps.Count -gt 0) {
    Write-Log "RESTART NEEDED: restart this PC to finish $($restartApps -join ', ')." 'WARN'
    Write-Machine "::RESTART::$($restartApps -join ', ')"
}
Write-Machine "::DONE::$(if ($anyFailed) { 1 } else { 0 })"
exit $(if ($anyFailed) { 1 } else { 0 })
