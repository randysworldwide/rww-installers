#Requires -Version 5.1
<#
.SYNOPSIS
    AppsDeploy v2 -- shared application manifest. Dot-sourced by BOTH the
    UI process (for detection scans) and the worker process (for actions).

.DESCRIPTION
    Repo: randysworldwide/rww-installers
    Path: Scripts/AppsDeploy2/AppsDeploy-Manifest.ps1

    REDESIGN NOTE: unlike v1's 65 per-app script files, v2 is
    manifest-driven. Each app declares:

      Name        - display name (unique key)
      Category    - selection-UI grouping
      Detect      - scriptblock returning $true/$false. Used three ways:
                    the UI's pre-check scan (installed = box starts
                    checked), the worker's pre-action skip guard, and
                    the worker's post-action verification. Detection IS
                    the ground truth everywhere -- exit codes never
                    outrank it.
      Install     - action spec (see engines below)
      Uninstall   - action spec
      Notes       - optional tooltip text

    ACTION ENGINES (worker implements these generically):
      @{ Engine='Winget';  Id='<winget id>' }
          silent:      winget install/uninstall --id <Id> -e --silent ...
          interactive: same with --interactive instead of --silent
      @{ Engine='Msi';     Url='<direct url>'; Properties='<extra props>' }
          downloads the MSI, msiexec /i ... (/qn when silent). Install only.
      @{ Engine='MsiRegistry'; DisplayNameLike='<pattern>' }
          finds the ARP entry, extracts {ProductCode}, msiexec /x with
          MSIRESTARTMANAGERCONTROL=Disable (prevents the confirmed
          Restart Manager explorer-kill behavior). Uninstall only.
      @{ Engine='Custom';  Script={ param($Context) ... } }
          escape hatch for the complex ports to come (ZAC, Office/ODT,
          SentinelOne passphrase, share-based installs). $Context carries
          Interactive, Log (scriptblock), and StageDir.

    v1 SCOPE: three apps, every engine/path proven in real RWW logs --
    Chrome's direct-MSI install (replaced winget after a confirmed
    manifest-hash failure), and winget install+uninstall for VLC and
    7-Zip (both succeeded in real test runs). The remaining ~23 apps
    port in after the architecture is bench-validated.
#>

# ---------------------------------------------------------------------
# Version helpers: what is installed, and what is the newest available.
#
# INSTALLED version is always read locally (Add/Remove Programs registry
# data or the Appx package), so it shows in every kind of session.
#
# LATEST version comes from winget's own published source index, read
# DIRECTLY: https://cdn.winget.microsoft.com/cache/source2.msix is a ZIP
# holding a SQLite database whose 'packages' table has 'id' and
# 'latest_version' columns (per winget-cli's Schema/2_0 source). Reading
# the file ourselves means the lookup does NOT need the winget client to
# work -- which matters, because winget refuses to run for an account
# that is not the signed-in user (the elevation-account limitation) and
# is usually unavailable as SYSTEM. Windows ships SQLite as
# winsqlite3.dll, so no extra component is needed.
#
# Per-app manifest fields that drive this:
#   VersionOf = @{ Arp = '<DisplayName pattern>'[, ...] }   ARP entries
#               @{ ProductCodes = @('{GUID}', ...) }         exact MSI keys
#               @{ Appx = @('Package.Name', ...) }           packaged apps
#               { scriptblock returning a version string }   anything else
#   LatestId  = '<winget package id>' to look up the newest version.
#               Defaults to Install.Id for Winget-engine installs; set
#               it explicitly for apps installed another way, or to ''
#               to opt out. May be a scriptblock that returns the id
#               (a Winget Update spec's Id may be one too).
# ---------------------------------------------------------------------
$script:ArpCache = $null

function Update-ArpCache {
    # One pass over the uninstall keys, reused for every app in a scan.
    $script:ArpCache = @(Get-ItemProperty `
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
        -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName })
}

function Compare-VersionLoose {
    # Compares two version strings by their first dotted-number run
    # ('v1.95.3' -> 1.95.3, '25.001.20997' -> 25.1.20997). Returns -1, 0
    # or 1; $null when either side has no numbers to compare. Missing
    # trailing parts count as zero, so 10.0.0 equals 10.0.0.0.
    param([string]$A, [string]$B)
    $ma = [regex]::Match([string]$A, '\d+(\.\d+)*')
    $mb = [regex]::Match([string]$B, '\d+(\.\d+)*')
    if (-not $ma.Success -or -not $mb.Success) { return $null }
    $pa = @($ma.Value.Split('.'))
    $pb = @($mb.Value.Split('.'))
    $n = [math]::Max($pa.Count, $pb.Count)
    for ($i = 0; $i -lt $n; $i++) {
        $x = if ($i -lt $pa.Count) { [decimal]$pa[$i] } else { [decimal]0 }
        $y = if ($i -lt $pb.Count) { [decimal]$pb[$i] } else { [decimal]0 }
        if ($x -lt $y) { return -1 }
        if ($x -gt $y) { return 1 }
    }
    return 0
}

function Get-AppInstalledVersion {
    # The installed version of one manifest app, or $null when it is not
    # installed / the entry declares no VersionOf.
    param([hashtable]$App)
    $spec = $App.VersionOf
    if (-not $spec) { return $null }
    try {
        if ($spec -is [scriptblock]) {
            $v = & $spec
            if ($v) { return [string]$v } else { return $null }
        }
        $vers = @()
        if ($spec.Appx) {
            foreach ($pkgName in @($spec.Appx)) {
                $vers += @(Get-AppxPackage -AllUsers -Name $pkgName -ErrorAction SilentlyContinue |
                    ForEach-Object { [string]$_.Version })
            }
            # A package provisioned for all users counts even before
            # any user has signed in and received it.
            $vers += @(Get-ProvisionedPackages | Where-Object { $_.DisplayName -in @($spec.Appx) } |
                ForEach-Object { [string]$_.Version })
        } else {
            if ($null -eq $script:ArpCache) { Update-ArpCache }
            $hits = @()
            if ($spec.ProductCodes) {
                $hits = @($script:ArpCache | Where-Object { $_.PSChildName -in @($spec.ProductCodes) })
            } elseif ($spec.Arp) {
                foreach ($pat in @($spec.Arp)) {
                    $hits += @($script:ArpCache | Where-Object { $_.DisplayName -like $pat })
                }
            }
            $vers = @($hits | ForEach-Object { [string]$_.DisplayVersion })
        }
        $vers = @($vers | Where-Object { $_ })
        if ($vers.Count -eq 0) { return $null }
        # Several entries (x64 + x86, old + new side by side): the
        # highest is the one worth showing.
        $best = $vers[0]
        foreach ($v in $vers) {
            if ((Compare-VersionLoose $v $best) -gt 0) { $best = $v }
        }
        return $best
    } catch { return $null }
}

# ---------------------------------------------------------------------
# Install methods. An entry's top-level Install / Update / LatestId are
# its DEFAULT method (named by MethodName). An entry may also list
# alternates:
#     MethodName = 'Google installer'
#     Methods    = @( @{ Name = 'winget'; Install = @{ ... } } )
# An alternate overrides any top-level keys it names (Install, Update,
# Uninstall, Repair, LatestId, VersionSources). The tech picks one on
# the app's row; nothing switches by itself. Everything that asks 'how
# is this app installed / updated / what is its newest version' goes
# through Get-AppEffective, so the answer follows the chosen method:
# the newest version shown is the one THAT method would install.
# ---------------------------------------------------------------------
$script:MethodChoice = @{}

function Get-AppDefaultMethodName {
    # What to call the entry's default install method on its row: the
    # entry's own MethodName, else a name worked out from its engine.
    param([hashtable]$App)
    if ($App.MethodName) { return [string]$App.MethodName }
    $spec = $App.Install
    if ($spec -isnot [hashtable]) { return 'Default' }
    switch ([string]$spec.Engine) {
        'Winget' { return 'winget' }
        'Msi'    { return 'Vendor MSI' }
        'Odt'    { return 'Office ODT' }
        default  { if ($spec.NeedsShare) { return 'Network share' } else { return 'Custom' } }
    }
}

function Get-AppMethodNames {
    # Default method's name first, then any alternates. One name means
    # the entry has no alternates (its dropdown shows greyed out).
    param([hashtable]$App)
    $names = @(Get-AppDefaultMethodName $App)
    foreach ($m in @($App.Methods)) { if ($m) { $names += [string]$m.Name } }
    return $names
}

function Set-AppMethodChoice {
    param([string]$Name, [string]$Method)
    $script:MethodChoice[$Name] = $Method
}

function Get-AppMethodChoice {
    # The chosen ALTERNATE method's name, or '' while the default is in
    # use (or the app has no alternates).
    param([string]$Name)
    $app = $script:AppManifest | Where-Object { $_.Name -eq $Name } | Select-Object -First 1
    if (-not $app -or -not $app.ContainsKey('Methods')) { return '' }
    $want = [string]$script:MethodChoice[$Name]
    if ($want -and (@($app.Methods) | Where-Object { [string]$_.Name -eq $want })) { return $want }
    return ''
}

function Get-AppEffective {
    # The entry as the chosen method sees it: a copy with the alternate's
    # keys laid over the top-level ones. The entry itself when the
    # default method is in use.
    param([hashtable]$App)
    if (-not $App -or $App.ContainsKey('__Effective') -or -not $App.ContainsKey('Methods')) { return $App }
    $want = Get-AppMethodChoice -Name $App.Name
    if (-not $want) { return $App }
    $alt = @($App.Methods) | Where-Object { [string]$_.Name -eq $want } | Select-Object -First 1
    $eff = @{}
    foreach ($k in $App.Keys) { $eff[$k] = $App[$k] }
    # An alternate that installs differently does not inherit the
    # default method's update path or version source.
    if ($alt.ContainsKey('Install')) { foreach ($k in @('Update', 'LatestId', 'VersionSources', 'Repair')) { $eff.Remove($k) } }
    foreach ($k in $alt.Keys) { if ($k -ne 'Name') { $eff[$k] = $alt[$k] } }
    $eff['__Effective'] = $want
    return $eff
}

function Get-AppLatestId {
    # Which winget package id answers 'what is the newest version of
    # this app?' -- or $null when there is nothing to look up. Follows
    # the chosen install method: the version shown is the one that
    # method installs, so a method that is not winget shows none unless
    # the entry names a LatestId for it.
    param([hashtable]$App)
    $App = Get-AppEffective $App
    if ($App.ContainsKey('LatestId')) {
        # A scriptblock picks the id at run time (e.g. Node.js follows
        # the major version that is installed).
        if ($App.LatestId -is [scriptblock]) {
            $dyn = $null
            try { $dyn = & $App.LatestId } catch {}
            if ($dyn) { return [string]$dyn } else { return $null }
        }
        if ($App.LatestId) { return [string]$App.LatestId } else { return $null }
    }
    if ($App.Install -is [hashtable] -and $App.Install.Engine -eq 'Winget' -and $App.Install.Id) {
        return [string]$App.Install.Id
    }
    return $null
}

function Get-NodeLineId {
    # Which winget package tracks the Node.js that is INSTALLED?
    # Node is published under several ids at once: OpenJS.NodeJS.LTS
    # (whatever the LTS line is today) and one id per major version
    # (OpenJS.NodeJS.24, ...). winget files an installed copy under its
    # VERSIONED id (CONFIRMED on WSWA1ITG070: 'winget list node' showed
    # Node 24.14.0 as OpenJS.NodeJS.24 with 24.22.3 available, while
    # 'upgrade --id OpenJS.NodeJS.LTS' found nothing). The menu uses this
    # id as an extra source for the update-version dropdown, so a tech
    # can stay on the installed major line (24.x) instead of taking the
    # default jump to the newest LTS.
    if ($null -eq $script:ArpCache) { Update-ArpCache }
    $e = $script:ArpCache | Where-Object { $_.DisplayName -eq 'Node.js' } | Select-Object -First 1
    if ($e -and ([string]$e.DisplayVersion -match '^(\d+)\.')) { return ('OpenJS.NodeJS.' + $Matches[1]) }
    return 'OpenJS.NodeJS.LTS'
}

function Get-AppUpdateId {
    # The winget package id an Update of this app goes to: an explicit
    # Winget Update spec's Id, else the Winget install Id.
    param([hashtable]$App)
    $App = Get-AppEffective $App
    $id = $null
    if ($App.ContainsKey('Update') -and $App.Update -is [hashtable] -and $App.Update.Engine -eq 'Winget') { $id = $App.Update.Id }
    elseif ($App.Install -is [hashtable] -and $App.Install.Engine -eq 'Winget') { $id = $App.Install.Id }
    if ($id -is [scriptblock]) { try { $id = & $id } catch { $id = $null } }
    if ($id) { return [string]$id } else { return $null }
}

function Get-AppVersionSourceIds {
    # Every winget id whose published versions the update-version
    # dropdown should offer: the update id first, then any extras the
    # entry lists in VersionSources (ids or scriptblocks returning one).
    param([hashtable]$App)
    $App = Get-AppEffective $App
    $ids = @()
    $main = Get-AppUpdateId $App
    if ($main) { $ids += $main }
    foreach ($extra in @($App.VersionSources)) {
        $x = $extra
        if ($x -is [scriptblock]) { try { $x = & $x } catch { $x = $null } }
        if ($x -and ([string]$x -notin $ids)) { $ids += [string]$x }
    }
    # Plain return on purpose (callers wrap in @()): a ',$ids' return
    # NESTS when the caller also wraps it, and the two ids then reached
    # winget glued together as one (caught in testing).
    return $ids
}

function Select-UpgradeChoices {
    # From raw version entries (@{ Version; Id }), keep the ones NEWER
    # than what is installed, drop duplicates (first source wins), and
    # return them newest first. This is what a tech picks from.
    param($Versions, [string]$InstalledVersion, [int]$Max = 30)
    $seen = @{}
    $keep = @()
    foreach ($v in @($Versions)) {
        $ver = [string]$v.Version
        if (-not $ver -or $seen.ContainsKey($ver)) { continue }
        if ($InstalledVersion) {
            $c = Compare-VersionLoose $ver $InstalledVersion
            if ($null -eq $c -or $c -le 0) { continue }
        }
        $seen[$ver] = $true
        $keep += $v
    }
    # Newest first. Lists are short, so a plain selection sort with the
    # loose comparer is fine (Sort-Object cannot use a custom comparer).
    $arr = @($keep)
    for ($i = 0; $i -lt $arr.Count - 1; $i++) {
        $best = $i
        for ($j = $i + 1; $j -lt $arr.Count; $j++) {
            if ((Compare-VersionLoose ([string]$arr[$j].Version) ([string]$arr[$best].Version)) -gt 0) { $best = $j }
        }
        if ($best -ne $i) { $tmp = $arr[$i]; $arr[$i] = $arr[$best]; $arr[$best] = $tmp }
    }
    if ($arr.Count -gt $Max) { $arr = @($arr[0..($Max - 1)]) }
    return $arr   # plain return; callers wrap in @() (see Get-AppVersionSourceIds)
}

function Get-WingetVersionList {
    # Every published version of the given winget package ids, via
    # 'winget show --versions'. Unlike the latest-version lookup this
    # DOES need a working winget client -- which is fine, because the
    # list only matters where an update can actually run. Returns a
    # hashtable: Versions = @( @{ Version; Id } ... ), plus
    # '__status' ('ok' | 'failed') and '__detail'.
    # SELF-CONTAINED (runs on a background thread in the menu), and it
    # starts winget with no window: the menu process has no console, so
    # a plainly launched console program would flash one on screen.
    param([string[]]$Ids, [int]$TimeoutSeconds = 45)
    $result = @{ '__status' = 'failed'; '__detail' = ''; 'Versions' = @() }
    try {
        $winget = $null
        $cmd = Get-Command winget.exe -ErrorAction SilentlyContinue
        if ($cmd) { $winget = $cmd.Source }
        if (-not $winget) {
            $cand = Get-ChildItem (Join-Path $env:ProgramFiles 'WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe') -ErrorAction SilentlyContinue |
                Sort-Object FullName -Descending | Select-Object -First 1
            if ($cand) { $winget = $cand.FullName }
        }
        if (-not $winget) { $result['__detail'] = 'winget.exe was not found'; return $result }
        $all = @()
        $notes = @()
        foreach ($id in @($Ids)) {
            if (-not $id) { continue }
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $winget
            $psi.Arguments = ('show --id "{0}" -e --versions --source winget --accept-source-agreements --disable-interactivity' -f $id)
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
            $proc = [System.Diagnostics.Process]::Start($psi)
            $outTask = $proc.StandardOutput.ReadToEndAsync()
            $errTask = $proc.StandardError.ReadToEndAsync()
            if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
                try { $proc.Kill() } catch {}
                $notes += ('{0}: winget did not answer in {1}s' -f $id, $TimeoutSeconds)
                continue
            }
            $text = [string]$outTask.Result
            if ($proc.ExitCode -ne 0) {
                $notes += ('{0}: winget exit code {1}' -f $id, $proc.ExitCode)
                continue
            }
            # Output is a one-column table: a 'Version' header, a line
            # of dashes, then one version per line.
            $pastHeader = $false
            foreach ($raw in ($text -split "`r?`n")) {
                $line = ([string](($raw -split "`r")[-1])).Trim()
                if (-not $pastHeader) {
                    if ($line -match '^-{3,}$') { $pastHeader = $true }
                    continue
                }
                if ($line -match '^\d[\w\.\-\+]*$') { $all += @{ Version = $line; Id = [string]$id } }
            }
        }
        $result['Versions'] = $all
        if ($all.Count -gt 0) {
            $result['__status'] = 'ok'
            if ($notes.Count -gt 0) { $result['__detail'] = ($notes -join '; ') }
        } else {
            $result['__detail'] = if ($notes.Count -gt 0) { $notes -join '; ' } else { 'winget listed no versions' }
        }
    } catch {
        $result['__detail'] = $_.Exception.Message
    }
    return $result
}

function Test-AppUpdatable {
    # Can this tool update the app? An explicit Update spec, or a plain
    # Winget install (which updates via 'winget upgrade' with the same
    # Id). Everything else manages its own updates.
    param([hashtable]$App)
    $App = Get-AppEffective $App
    return [bool]($App.ContainsKey('Update') -or ($App.Install -is [hashtable] -and $App.Install.Engine -eq 'Winget'))
}

function Get-WingetLatestVersions {
    # Newest published version for each winget package id, read straight
    # from winget's source index (see the header above). Returns a
    # hashtable: id -> version, plus two bookkeeping keys:
    #   '__status' = 'ok' | 'stale' (served from an old cache) | 'failed'
    #   '__detail' = a short human-readable note for the menu's footer
    # SELF-CONTAINED on purpose (no calls to other functions in this
    # file): the menu runs it on a background thread so the window never
    # waits on the network.
    param(
        [string[]]$Ids,
        [string]$CacheDir = (Join-Path $env:ProgramData 'RWW\AppsDeploy\Cache'),
        [int]$MaxAgeMinutes = 240,
        [string]$SqliteLibrary = 'winsqlite3.dll'
    )
    $result = @{ '__status' = 'failed'; '__detail' = '' }
    if (-not $Ids -or $Ids.Count -eq 0) { $result['__status'] = 'ok'; return $result }
    try {
        if (-not (Test-Path -LiteralPath $CacheDir)) { New-Item -Path $CacheDir -ItemType Directory -Force | Out-Null }
        $msix = Join-Path $CacheDir 'source2.msix'
        $db   = Join-Path $CacheDir 'index.db'
        $downloadNote = ''
        $fresh = (Test-Path -LiteralPath $msix) -and
                 (((Get-Date) - (Get-Item -LiteralPath $msix).LastWriteTime).TotalMinutes -lt $MaxAgeMinutes)
        if (-not $fresh) {
            $tmp = "$msix.new"
            try {
                try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}
                $rq = [System.Net.HttpWebRequest]::Create('https://cdn.winget.microsoft.com/cache/source2.msix')
                $rq.UserAgent = 'RWW-AppsDeploy/2'
                $rq.Timeout = 15000
                $rq.ReadWriteTimeout = 20000
                $rs = $rq.GetResponse()
                try {
                    $in = $rs.GetResponseStream()
                    $out = [System.IO.File]::Create($tmp)
                    try { $in.CopyTo($out) } finally { $out.Close() }
                } finally { $rs.Close() }
                # A real index is a ZIP ('PK'); a web filter's block page
                # is not -- never let one replace a good cache.
                $fs = [System.IO.File]::OpenRead($tmp)
                $sig = New-Object byte[] 2
                try { [void]$fs.Read($sig, 0, 2) } finally { $fs.Close() }
                if ($sig[0] -eq 0x50 -and $sig[1] -eq 0x4B) {
                    Move-Item -LiteralPath $tmp -Destination $msix -Force
                    if (Test-Path -LiteralPath $db) { Remove-Item -LiteralPath $db -Force }
                } else {
                    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
                    $downloadNote = 'the download was not a package (web filter?)'
                }
            } catch {
                $downloadNote = $_.Exception.Message
                Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            }
        }
        if (-not (Test-Path -LiteralPath $msix)) {
            $result['__detail'] = "could not download winget's index: $downloadNote"
            return $result
        }
        if (-not (Test-Path -LiteralPath $db)) {
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $zip = [System.IO.Compression.ZipFile]::OpenRead($msix)
            try {
                $entry = $zip.Entries | Where-Object { $_.Name -eq 'index.db' } | Select-Object -First 1
                if (-not $entry) {
                    $result['__detail'] = "winget's index package has no index.db inside (format changed?)"
                    return $result
                }
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $db, $true)
            } finally { $zip.Dispose() }
        }
        $typeName = 'RwwSqlite_' + ($SqliteLibrary -replace '[^A-Za-z0-9]', '_')
        if (-not ($typeName -as [type])) {
            $code = @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class $typeName {
    const string Lib = "$SqliteLibrary";
    [DllImport(Lib, EntryPoint = "sqlite3_open_v2")] static extern int Open(byte[] filename, out IntPtr db, int flags, IntPtr vfs);
    [DllImport(Lib, EntryPoint = "sqlite3_prepare_v2")] static extern int Prepare(IntPtr db, byte[] sql, int nByte, out IntPtr stmt, IntPtr tail);
    [DllImport(Lib, EntryPoint = "sqlite3_step")] static extern int Step(IntPtr stmt);
    [DllImport(Lib, EntryPoint = "sqlite3_column_text")] static extern IntPtr ColText(IntPtr stmt, int col);
    [DllImport(Lib, EntryPoint = "sqlite3_column_bytes")] static extern int ColBytes(IntPtr stmt, int col);
    [DllImport(Lib, EntryPoint = "sqlite3_finalize")] static extern int Fin(IntPtr stmt);
    [DllImport(Lib, EntryPoint = "sqlite3_close")] static extern int Close(IntPtr db);
    static byte[] Z(string s) {
        byte[] b = Encoding.UTF8.GetBytes(s);
        byte[] z = new byte[b.Length + 1];
        Array.Copy(b, z, b.Length);
        return z;
    }
    static string Txt(IntPtr stmt, int col) {
        IntPtr p = ColText(stmt, col);
        if (p == IntPtr.Zero) return null;
        int n = ColBytes(stmt, col);
        byte[] b = new byte[n];
        Marshal.Copy(p, b, 0, n);
        return Encoding.UTF8.GetString(b);
    }
    // Runs a two-column SELECT and returns column0 -> column1.
    public static Dictionary<string, string> Pairs(string dbPath, string sql) {
        Dictionary<string, string> r = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        IntPtr db;
        int rc = Open(Z(dbPath), out db, 1, IntPtr.Zero);   // 1 = SQLITE_OPEN_READONLY
        if (rc != 0) { if (db != IntPtr.Zero) Close(db); throw new Exception("sqlite open failed (" + rc + ")"); }
        try {
            IntPtr st;
            rc = Prepare(db, Z(sql), -1, out st, IntPtr.Zero);
            if (rc != 0) throw new Exception("sqlite prepare failed (" + rc + ")");
            try {
                while (Step(st) == 100) {   // 100 = SQLITE_ROW
                    string k = Txt(st, 0);
                    if (k != null) r[k] = Txt(st, 1);
                }
            } finally { Fin(st); }
        } finally { Close(db); }
        return r;
    }
}
"@
            Add-Type -TypeDefinition $code
        }
        $list = (@($Ids) | ForEach-Object { "'" + ([string]$_ -replace "'", "''") + "'" }) -join ','
        $rows = ($typeName -as [type])::Pairs($db, "SELECT id, latest_version FROM packages WHERE id COLLATE NOCASE IN ($list)")
        foreach ($k in $rows.Keys) { $result[[string]$k] = [string]$rows[$k] }
        if ($downloadNote) {
            $result['__status'] = 'stale'
            $result['__detail'] = "using a cached index (refresh failed: $downloadNote)"
        } else {
            $result['__status'] = 'ok'
        }
    } catch {
        $result['__detail'] = $_.Exception.Message
    }
    return $result
}

# ---------------------------------------------------------------------
# Machine-wide install of packaged (MSIX) apps, straight from the winget
# catalog -- no winget client involved.
#
# WHY: winget installs an MSIX for the account running it only. Techs
# run this tool as the local Administrator or as SYSTEM (Backstage), so
# a per-user install lands in the wrong profile or cannot run at all.
# Aaron's rule: everything installs machine-wide. For MSIX that means
# PROVISIONING the package (Add-AppxProvisionedPackage): every user
# gets it at their next sign-in.
#
# HOW: the winget catalog is a public GitHub repo of small YAML files.
# Each package version has '<Id>.installer.yaml' naming the installer's
# download URL, its SHA-256, and the packages it depends on. This code
# reads that file, downloads the installer, checks the hash, makes sure
# each dependency is on the machine, and provisions the package.
# ---------------------------------------------------------------------
$script:ProvCache = $null
$script:UseScanCache = $false

function Start-ScanCache {
    # Menu scans call this once per scan: Add/Remove Programs and the
    # provisioned-package list are then read once and reused for every
    # app. The WORKER never calls it, so its detection is always live.
    $script:UseScanCache = $true
    Update-ArpCache
    $script:ProvCache = $null
}

function Get-ProvisionedPackages {
    # Packages provisioned for all users on this machine.
    if ($script:UseScanCache -and $null -ne $script:ProvCache) { return $script:ProvCache }
    $p = @(Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue)
    if ($script:UseScanCache) { $script:ProvCache = $p }
    return $p
}

function ConvertFrom-WingetInstallerYaml {
    # Pulls the few fields this tool needs out of a winget installer
    # manifest. Not a general YAML parser: it understands the fixed
    # layout these files use (top-level keys, then an 'Installers:' list
    # with one '- Architecture:' block per architecture; a value given
    # inside a block overrides the top-level one).
    param([string]$Text, [string]$Arch = 'x64')
    $lines = @($Text -split "`r?`n" | Where-Object { $_ -notmatch '^\s*#' -and $_.Trim() })
    $root = @()
    $blocks = @()
    $cur = $null
    $inInstallers = $false
    foreach ($ln in $lines) {
        if ($ln -match '^Installers:\s*$') { $inInstallers = $true; continue }
        if ($inInstallers) {
            if ($ln -match '^\S' -and $ln -notmatch '^- ') {
                # back at a top-level key: the Installers list is over
                $inInstallers = $false
                if ($null -ne $cur) { $blocks += , $cur; $cur = $null }
                $root += $ln
                continue
            }
            if ($ln -match '^- ') {
                if ($null -ne $cur) { $blocks += , $cur }
                $cur = @($ln)
            } elseif ($null -ne $cur) {
                $cur += $ln
            }
            continue
        }
        $root += $ln
    }
    if ($null -ne $cur) { $blocks += , $cur }

    $clean = { param($v) if ($null -eq $v) { return $null } ([string]$v).Trim().Trim("'").Trim('"') }
    # A key at the START of a top-level line (never a nested one).
    $rootKey = {
        param($key)
        foreach ($l in $root) { if ($l -match ('^' + [regex]::Escape($key) + ':\s*(\S.*)$')) { return (& $clean $Matches[1]) } }
        return $null
    }
    # A key anywhere in a set of lines (indented, or after a list dash).
    $anyKey = {
        param($set, $key)
        foreach ($l in @($set)) { if ($l -match ('^\s*(?:-\s+)?' + [regex]::Escape($key) + ':\s*(\S.*)$')) { return (& $clean $Matches[1]) } }
        return $null
    }
    # '- PackageIdentifier: X' entries (with optional MinimumVersion)
    # that follow a 'PackageDependencies:' line.
    $deps = {
        param($set)
        $found = @()
        $on = $false
        foreach ($l in @($set)) {
            if ($l -match '^\s*PackageDependencies:\s*$') { $on = $true; continue }
            if (-not $on) { continue }
            if ($l -match '^\s*-\s*PackageIdentifier:\s*(\S+)') {
                $found += @{ Id = (& $clean $Matches[1]); MinVersion = $null }
            } elseif ($l -match '^\s*MinimumVersion:\s*(\S+)' -and $found.Count -gt 0) {
                $found[$found.Count - 1].MinVersion = (& $clean $Matches[1])
            } else {
                $on = $false
            }
        }
        return $found
    }

    $pick = $null
    foreach ($want in @($Arch, 'x64', 'neutral')) {
        foreach ($b in $blocks) {
            if ((& $anyKey $b 'Architecture') -eq $want) { $pick = $b; break }
        }
        if ($null -ne $pick) { break }
    }
    if ($null -eq $pick -and $blocks.Count -gt 0) { $pick = $blocks[0] }
    if ($null -eq $pick) { return $null }

    $firstOf = { param($a, $b) if ($a) { $a } else { $b } }
    $blockDeps = @(& $deps $pick)
    $rootDeps = @(& $deps $root)
    return @{
        Type         = (& $firstOf (& $anyKey $pick 'InstallerType') (& $rootKey 'InstallerType'))
        NestedType   = (& $firstOf (& $anyKey $pick 'NestedInstallerType') (& $rootKey 'NestedInstallerType'))
        NestedPath   = (& $firstOf (& $anyKey $pick 'RelativeFilePath') (& $anyKey $root 'RelativeFilePath'))
        Url          = (& $anyKey $pick 'InstallerUrl')
        Sha256       = (& $anyKey $pick 'InstallerSha256')
        Family       = (& $firstOf (& $anyKey $pick 'PackageFamilyName') (& $rootKey 'PackageFamilyName'))
        Silent       = (& $firstOf (& $anyKey $pick 'Silent') (& $anyKey $root 'Silent'))
        Dependencies = $(if ($blockDeps.Count -gt 0) { $blockDeps } else { $rootDeps })
    }
}

function Get-WingetCatalogText {
    # Fetches one file from the public winget catalog on GitHub
    # (microsoft/winget-pkgs) and returns its text; throws when it
    # cannot. A published version's file never changes, so each one is
    # kept on disk after the first read. GitHub rate-limits anonymous
    # reads per public IP address (CONFIRMED: a Windows App update got
    # '429 Too Many Requests'), so a refused read is tried through
    # GitHub's API address, which is limited separately, and then once
    # more after a wait.
    param([string]$Path)
    $cacheDir = Join-Path $env:ProgramData 'RWW\AppsDeploy\Cache\Catalog'
    $cacheFile = Join-Path $cacheDir (($Path -replace '[\\/:*?"<>|]', '_'))
    if (Test-Path -LiteralPath $cacheFile) {
        $cached = [System.IO.File]::ReadAllText($cacheFile)
        if ($cached -match 'PackageIdentifier:') { return $cached }
    }
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}
    $fetch = {
        param([string]$Url, [string]$Accept)
        $rq = [System.Net.HttpWebRequest]::Create($Url)
        $rq.UserAgent = 'RWW-AppsDeploy/2'
        $rq.Timeout = 20000
        if ($Accept) { $rq.Accept = $Accept }
        $rs = $rq.GetResponse()
        try {
            $rd = New-Object System.IO.StreamReader($rs.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $rd.ReadToEnd()
        } finally { $rs.Close() }
    }
    $rawUrl = 'https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/' + $Path
    $apiUrl = 'https://api.github.com/repos/microsoft/winget-pkgs/contents/manifests/' + $Path + '?ref=master'
    $attempts = @(
        @{ Url = $rawUrl; Accept = ''; Wait = 0 },
        @{ Url = $apiUrl; Accept = 'application/vnd.github.raw'; Wait = 0 },
        @{ Url = $rawUrl; Accept = ''; Wait = 20 }
    )
    $text = $null
    $lastError = $null
    foreach ($a in $attempts) {
        if ($a.Wait) { Start-Sleep -Seconds $a.Wait }
        try {
            $text = [string](& $fetch $a.Url $a.Accept)
            if ($text -match 'PackageIdentifier:') { break }
            $lastError = 'the reply was not a catalog entry'
            $text = $null
        } catch {
            $lastError = $_.Exception.Message
            # Only a rate limit or a server-side error is worth another
            # try; 'not found' and the like are final.
            if ($lastError -notmatch '\((429|403|5\d\d)\)|timed out|could not be resolved|Unable to connect') { break }
        }
    }
    if (-not $text) { throw $lastError }
    try {
        if (-not (Test-Path -LiteralPath $cacheDir)) { New-Item -Path $cacheDir -ItemType Directory -Force | Out-Null }
        [System.IO.File]::WriteAllText($cacheFile, $text)
    } catch {}
    return $text
}

function Get-WingetCatalogInstaller {
    # Reads one package version's installer manifest from the public
    # winget catalog on GitHub. Returns the parsed fields, or $null
    # (with the reason in $script:CatalogError) when it cannot.
    param([string]$Id, [string]$Version, [string]$Arch = 'x64')
    $script:CatalogError = ''
    try {
        $parts = $Id.Split('.')
        $path = $parts[0].Substring(0, 1).ToLower() + '/' + ($parts -join '/') + '/' + $Version + '/' + $Id + '.installer.yaml'
        $text = Get-WingetCatalogText -Path $path
        $m = ConvertFrom-WingetInstallerYaml -Text $text -Arch $Arch
        if ($null -eq $m -or -not $m.Url) { $script:CatalogError = "the catalog entry for $Id $Version lists no installer"; return $null }
        return $m
    } catch {
        $script:CatalogError = "could not read the catalog entry for $Id $Version ($($_.Exception.Message))"
        return $null
    }
}

function Install-CatalogMsixMachineWide {
    # Installs (provisions) a packaged app for ALL users. Runs in the
    # worker, from a manifest Custom script:
    #     Install-CatalogMsixMachineWide -Context $Context -Id 'Microsoft.WindowsApp'
    # $Context.Version, when set, is the exact version to install (the
    # tech picked it); otherwise the newest published version is used.
    # Success or failure is judged afterwards by the app's Detect.
    param($Context, [string]$Id)
    $log = $Context.Log
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }

    $ver = [string]$Context.Version
    if (-not $ver) {
        $lv = Get-WingetLatestVersions -Ids @($Id)
        $ver = [string]$lv[$Id]
        if (-not $ver) {
            & $log "Could not find the newest version of $Id in winget's index ($($lv['__detail']))." 'ERROR'
            return
        }
    }
    $m = Get-WingetCatalogInstaller -Id $Id -Version $ver -Arch $arch
    if ($null -eq $m) { & $log "Cannot install ${Id}: $script:CatalogError." 'ERROR'; return }
    if ($m.Type -notin @('msix', 'appx')) {
        & $log "$Id $ver is published as '$($m.Type)', not as an MSIX package -- it cannot be provisioned this way." 'ERROR'
        return
    }

    $allPkgs = @(Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue)
    # Already at (or past) this version? Nothing to do for an install or
    # update; a Repair re-provisions anyway.
    if ($m.Family -and $Context.Action -ne 'Repair') {
        $have = $null
        foreach ($p in @($allPkgs | Where-Object { $_.PackageFamilyName -eq $m.Family })) {
            if ($null -eq $have -or (Compare-VersionLoose ([string]$p.Version) $have) -gt 0) { $have = [string]$p.Version }
        }
        foreach ($p in @(Get-ProvisionedPackages | Where-Object { $_.DisplayName -eq ($m.Family -replace '_.*$', '') })) {
            if ($null -eq $have -or (Compare-VersionLoose ([string]$p.Version) $have) -gt 0) { $have = [string]$p.Version }
        }
        if ($have -and (Compare-VersionLoose $have $ver) -ge 0 -and $Context.Action -eq 'Update') {
            & $log "$Id is already at $have -- nothing newer to apply."
            return
        }
    }

    $dir = Join-Path $Context.StageDir ('Msix\' + $Id)
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }

    # Downloads one catalog installer and checks it against the hash the
    # catalog publishes. Returns the local path, or $null on any doubt.
    $fetch = {
        param($entry, $label)
        $name = [System.IO.Path]::GetFileName(([uri]$entry.Url).AbsolutePath)
        if (-not $name) { $name = ($label -replace '[^A-Za-z0-9\.]', '_') + '.bin' }
        $dest = Join-Path $dir $name
        Invoke-LoggedDownload -Url $entry.Url -OutFile $dest
        if (-not (Test-Path -LiteralPath $dest)) { & $log "The download of $label did not produce a file." 'ERROR'; return $null }
        if ($entry.Sha256) {
            $got = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash
            if ($got -ne ([string]$entry.Sha256).ToUpper()) {
                & $log "The downloaded $label does not match the hash the winget catalog publishes -- refusing to install it." 'ERROR'
                Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue
                return $null
            }
            & $log "Verified the $label download against the catalog's hash."
        }
        return $dest
    }

    # Dependencies: frameworks the app needs. Skip any already on the
    # machine; otherwise fetch them from the catalog too.
    $depPaths = @()
    foreach ($d in @($m.Dependencies)) {
        if (-not $d -or -not $d.Id) { continue }
        $dlv = Get-WingetLatestVersions -Ids @($d.Id)
        $dver = [string]$dlv[$d.Id]
        if (-not $dver) { & $log "Dependency $($d.Id): not found in winget's index -- continuing without it." 'WARN'; continue }
        $dm = Get-WingetCatalogInstaller -Id $d.Id -Version $dver -Arch $arch
        if ($null -eq $dm) { & $log "Dependency $($d.Id): $script:CatalogError -- continuing without it." 'WARN'; continue }
        $present = $false
        if ($dm.Family) {
            foreach ($p in @($allPkgs | Where-Object { $_.PackageFamilyName -eq $dm.Family })) {
                if (-not $d.MinVersion -or (Compare-VersionLoose ([string]$p.Version) $d.MinVersion) -ge 0) { $present = $true; break }
            }
        }
        if ($present) { & $log "Dependency $($d.Id) is already on this machine."; continue }
        & $log "Dependency $($d.Id) is missing -- getting version $dver."
        $df = & $fetch $dm "dependency $($d.Id)"
        if (-not $df) { continue }
        if ($dm.Type -in @('msix', 'appx')) {
            $depPaths += $df
        } elseif ($dm.Type -eq 'zip' -and $dm.NestedPath) {
            $unz = Join-Path $dir ('dep_' + ($d.Id -replace '[^A-Za-z0-9]', '_'))
            if (Test-Path -LiteralPath $unz) { Remove-Item -LiteralPath $unz -Recurse -Force -ErrorAction SilentlyContinue }
            Expand-Archive -LiteralPath $df -DestinationPath $unz -Force
            $inner = Join-Path $unz ($dm.NestedPath -replace '/', '\')
            if (Test-Path -LiteralPath $inner) { $depPaths += $inner } else { & $log "Dependency $($d.Id): '$($dm.NestedPath)' was not inside the downloaded archive." 'WARN' }
        } else {
            # A framework shipped as its own installer (e.g. the Windows
            # App Runtime): it installs machine-wide by itself.
            $sw = if ($dm.Silent) { [string]$dm.Silent } else { '' }
            $dc = Invoke-ProcessStep -FilePath $df -Arguments $sw
            if ($null -ne $dc) { & $log "Dependency $($d.Id) installer exit code: $dc" }
        }
    }

    $file = & $fetch $m "$Id $ver package"
    if (-not $file) { return }
    & $log "Provisioning $Id $ver for all users (each user receives it at their next sign-in)..."
    try {
        if ($depPaths.Count -gt 0) {
            Add-AppxProvisionedPackage -Online -PackagePath $file -DependencyPackagePath $depPaths -SkipLicense -Regions 'all' -ErrorAction Stop | Out-Null
        } else {
            Add-AppxProvisionedPackage -Online -PackagePath $file -SkipLicense -Regions 'all' -ErrorAction Stop | Out-Null
        }
        & $log "Provisioned."
    } catch {
        if ($Context.Action -eq 'Repair') {
            & $log "Re-provisioning was refused, which Windows does when this exact version is already provisioned: $($_.Exception.Message)" 'WARN'
        } else {
            & $log "Provisioning failed: $($_.Exception.Message)" 'ERROR'
        }
    }
}

# Display order of the category cards in the menu: LAYERS, foundation
# first (Aaron's model) -- base runtimes every PC can carry, then the
# agents every company machine needs, then Office, then the per-user
# layers, with rarely-needed Development last. Edit freely: a category
# missing from this list falls to the end (alphabetically). Apps inside
# each category always sort by name -- the entries below can stay in
# any order.
$script:CategoryOrder = @(
    'Runtimes',
    'Agents',
    'Microsoft Office',
    'Communications',
    'Browsers',
    'Utilities',
    'Development'
)

# Profiles: named pre-selection sets. Choosing one in the menu CHECKS
# the listed apps (on top of whatever the machine already has) -- it
# never unchecks anything, and the desired-state diff still decides
# what actually runs, so already-installed apps are simply kept. App
# names must match the manifest Names exactly; the menu calls out any
# that do not. Add profiles freely.
$script:Profiles = @(
    @{
        Name = 'Standard'
        Apps = @(
            '.NET Desktop Runtime 10',
            'Java (Temurin JRE)',
            'Visual C++ Redistributables',
            'Cisco Secure Client (VPN)',
            'ConnectWise Automate Agent',
            'SentinelOne Agent',
            'Office (Microsoft 365)',
            'Microsoft Teams',
            'ZAC',
            'Google Chrome',
            'Adobe Acrobat Reader',
            'Dell Command Update',
            'VLC Media Player',
            'Windows App',
            'Windows Terminal',
            'RPS and Reporting Center Shortcuts',
            'Microsoft VS Code'
        )
    }
    @{
        Name = 'Developer'
        Apps = @(
            '.NET Desktop Runtime 10',
            'Java (Temurin JRE)',
            'Visual C++ Redistributables',
            'Cisco Secure Client (VPN)',
            'ConnectWise Automate Agent',
            'SentinelOne Agent',
            'Office (Microsoft 365)',
            'MXAdmin',
            'Microsoft Teams',
            'ZAC',
            'Google Chrome',
            'Mozilla Firefox',
            '7-Zip',
            'Adobe Acrobat Reader',
            'Claude',
            'Dell Command Update',
            'VLC Media Player',
            'Windows App',
            'Windows Terminal',
            'RPS and Reporting Center Shortcuts',
            'Git',
            'GitHub CLI',
            'Microsoft VS Code',
            'Node.js'
        )
    }
)

$script:AppManifest = @(
    @{
        Name     = '7-Zip'
        Category = 'Utilities'
        VersionOf = @{ Arp = '7-Zip*' }
        Detect   = {
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -like '7-Zip*' })
        }
        Install   = @{ Engine = 'Winget'; Id = '7zip.7zip' }
        Uninstall = @{ Engine = 'Winget'; Id = '7zip.7zip' }
        Notes     = 'File archiver. Has a shell extension -- the worker watches for the known Restart Manager explorer-kill on uninstall and recovers it.'
    }
    @{
        Name     = 'VLC Media Player'
        Category = 'Utilities'
        VersionOf = @{ Arp = 'VLC media player*' }
        Detect   = {
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -like 'VLC media player*' })
        }
        # One engine per action, by design: this either installs
        # silently or fails visibly, and a tech re-runs interactively if
        # it keeps failing. (If winget itself is broken on a machine --
        # 0x8A15000F that survives a source update -- fix the machine:
        # winget source reset --force.)
        Install   = @{ Engine = 'Winget'; Id = 'VideoLAN.VLC' }
        # Registry (not Winget) on purpose: winget's 'silent' VLC
        # uninstall pops the NSIS 'Installer Language' dialog and removes
        # nothing (CONFIRMED on WSTEST001), while the registered
        # uninstall.exe /S is silent and works (CONFIRMED on two machines).
        Uninstall = @{ Engine = 'Registry'; DisplayNameLike = 'VLC media player*' }
        Notes     = 'Media player.'
    }
    @{
        Name     = 'Google Chrome'
        Category = 'Browsers'
        VersionOf = @{ Arp = 'Google Chrome*' }
        # Two install methods. DEFAULT: Google's own Enterprise MSI. It
        # always delivers Google's current build, and there is no winget
        # manifest behind it, so no 'latest' version is shown for it
        # (showing winget's number beside an install that does not come
        # from winget was misleading). ALTERNATE: winget's Google.Chrome
        # package -- its manifest version is then the 'latest', and the
        # row gets an Update button.
        MethodName = 'Google installer'
        Methods    = @(
            # winget's Chrome manifest has lagged Google's evergreen
            # installer before (hash mismatch on every attempt), which
            # is why it is the alternate and not the default.
            @{ Name = 'winget'; Install = @{ Engine = 'Winget'; Id = 'Google.Chrome' } }
        )
        Detect   = {
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -like 'Google Chrome*' })
        }
        # Direct Enterprise MSI from Google's own endpoint -- NOT winget.
        # Confirmed necessary in real testing: winget's community manifest
        # hash lagged Google's evergreen installer and failed every
        # attempt; this replacement then worked on real machines.
        Install   = @{ Engine = 'Msi'; Url = 'https://dl.google.com/chrome/install/GoogleChromeStandaloneEnterprise64.msi'; Properties = 'ALLUSERS=1' }
        Uninstall = @{ Engine = 'MsiRegistry'; DisplayNameLike = 'Google Chrome*' }
        Notes     = 'Installs from Google''s official Enterprise MSI endpoint (winget''s manifest hash proved unreliable for Chrome).'
    }
    @{
        Name     = 'Mozilla Firefox'
        Category = 'Browsers'
        VersionOf = @{ Arp = 'Mozilla Firefox*' }
        Detect   = {
            # ARP name embeds version/locale ('Mozilla Firefox (x64
            # en-US)'), hence the wildcard. Nothing else starts with
            # 'Mozilla Firefox'.
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -like 'Mozilla Firefox*' })
        }
        Install   = @{ Engine = 'Winget'; Id = 'Mozilla.Firefox' }
        # Registry (not Winget) on purpose: winget's 'silent' Firefox
        # uninstall launches helper.exe in full WIZARD mode and exits 0
        # without removing anything (CONFIRMED on WSTEST001 -- same class
        # as VLC). The Registry engine runs the registered helper.exe
        # with NSIS /S, Mozilla's documented silent uninstall.
        Uninstall = @{ Engine = 'Registry'; DisplayNameLike = 'Mozilla Firefox*' }
        Notes     = 'Firefox rapid-release channel, machine-wide. Self-updates once installed.'
    }
    @{
        Name     = 'Microsoft VS Code'
        Category = 'Development'
        VersionOf = @{ Arp = 'Microsoft Visual Studio Code*' }
        Detect   = {
            # HKLM only, like every Detect here: this tool installs
            # machine-wide (--scope machine picks VS Code's System
            # setup). A per-user VS Code lives in HKCU and is invisible
            # on purpose -- we neither own it nor can safely remove it
            # from another user's profile.
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -like 'Microsoft Visual Studio Code*' })
        }
        Install   = @{ Engine = 'Winget'; Id = 'Microsoft.VisualStudioCode' }
        # Registry (not Winget) on purpose: winget runs VS Code's Inno
        # quiet string (/SILENT), which flashes an uninstall progress
        # window (CONFIRMED on WSTEST001). The Registry engine's Inno
        # tier uses /VERYSILENT -- fully invisible.
        Uninstall = @{ Engine = 'Registry'; DisplayNameLike = 'Microsoft Visual Studio Code*' }
        Notes     = 'Machine-wide (System) setup, not the per-user installer.'
    }
    @{
        Name     = 'Windows Terminal'
        MethodName = 'winget catalog'
        Category = 'Utilities'
        VersionOf = @{ Appx = @('Microsoft.WindowsTerminal') }
        LatestId  = 'Microsoft.WindowsTerminal'
        # Packaged (MSIX) app, so all three legs differ from the
        # registry-based pattern:
        #  - Detect: packaged apps never appear in Add/Remove Programs.
        #    Installed for any user OR provisioned for all users counts.
        #  - Install: PROVISIONED machine-wide (Aaron's rule: everything
        #    installs for all users). winget would install it only for
        #    the account running the tool -- the local Administrator or
        #    SYSTEM, never the person who uses the machine. See
        #    Install-CatalogMsixMachineWide. Preinstalled on Windows 11,
        #    so this mostly stays checked and skipped.
        #  - Update: the same provisioning, with a newer version.
        #  - Uninstall: removed for ALL users and de-provisioned, so new
        #    profiles do not get it back.
        Detect   = {
            [bool]((Get-AppxPackage -AllUsers -Name 'Microsoft.WindowsTerminal' -ErrorAction SilentlyContinue) -or
                   (Get-ProvisionedPackages | Where-Object { $_.DisplayName -eq 'Microsoft.WindowsTerminal' }))
        }
        Install   = @{ Engine = 'Custom'; Script = {
            param($Context)
            Install-CatalogMsixMachineWide -Context $Context -Id 'Microsoft.WindowsTerminal'
        } }
        Update    = @{ Engine = 'Custom'; Script = {
            param($Context)
            Install-CatalogMsixMachineWide -Context $Context -Id 'Microsoft.WindowsTerminal'
        } }
        VersionSources = @('Microsoft.WindowsTerminal')
        Uninstall = @{ Engine = 'Custom'; Script = {
            param($Context)
            & $Context.Log "Removing the Windows Terminal package for all users..."
            Get-AppxPackage -AllUsers -Name 'Microsoft.WindowsTerminal' -ErrorAction SilentlyContinue |
                Remove-AppxPackage -AllUsers -ErrorAction SilentlyContinue
            $prov = Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -eq 'Microsoft.WindowsTerminal' }
            if ($prov) {
                & $Context.Log "De-provisioning Windows Terminal so new user profiles do not receive it..."
                $prov | Remove-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Out-Null
            }
        } }
        Notes     = 'Packaged (MSIX) app, preinstalled on Windows 11. Installed machine-wide: every user gets it at their next sign-in. Uninstall removes it for all users.'
    }
    @{
        Name     = 'Windows App'
        MethodName = 'winget catalog'
        Category = 'Utilities'
        VersionOf = @{ Appx = @('MicrosoftCorporationII.Windows365', 'MicrosoftCorporationII.WindowsApp') }
        LatestId  = 'Microsoft.WindowsApp'
        VersionSources = @('Microsoft.WindowsApp')
        # MSIX pattern (same as Windows Terminal). Identity gotcha: this
        # app grew out of the 'Windows 365' app, so its package identity
        # is historically MicrosoftCorporationII.Windows365, NOT
        # '...WindowsApp'. Detection matches BOTH candidate identities
        # EXACTLY -- never a '*WindowsApp*' wildcard, which would
        # false-positive on Microsoft.WindowsAppRuntime (preinstalled
        # everywhere). The first bench install proves which name is real:
        # 'verified by detection' only appears if one matched.
        Detect   = {
            [bool]((Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue |
                       Where-Object { $_.Name -in @('MicrosoftCorporationII.Windows365', 'MicrosoftCorporationII.WindowsApp') }) -or
                   (Get-ProvisionedPackages |
                       Where-Object { $_.DisplayName -in @('MicrosoftCorporationII.Windows365', 'MicrosoftCorporationII.WindowsApp') }))
        }
        # PROVISIONED machine-wide (Aaron's rule, 'especially so with
        # the Windows App'): the old per-user winget install put it in
        # the profile of whoever ran the tool -- the local Administrator
        # -- and could not run at all from Backstage. Its two framework
        # dependencies (VCLibs, Windows App Runtime) are checked and
        # installed first when missing.
        Install   = @{ Engine = 'Custom'; Script = {
            param($Context)
            Install-CatalogMsixMachineWide -Context $Context -Id 'Microsoft.WindowsApp'
        } }
        Update    = @{ Engine = 'Custom'; Script = {
            param($Context)
            Install-CatalogMsixMachineWide -Context $Context -Id 'Microsoft.WindowsApp'
        } }
        Uninstall = @{ Engine = 'Custom'; Script = {
            param($Context)
            & $Context.Log "Removing the Windows App package for all users..."
            Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -in @('MicrosoftCorporationII.Windows365', 'MicrosoftCorporationII.WindowsApp') } |
                Remove-AppxPackage -AllUsers -ErrorAction SilentlyContinue
            $prov = Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -in @('MicrosoftCorporationII.Windows365', 'MicrosoftCorporationII.WindowsApp') }
            if ($prov) {
                & $Context.Log "De-provisioning the Windows App so new user profiles do not receive it..."
                $prov | Remove-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Out-Null
            }
        } }
        Notes     = 'Microsoft''s remote desktop / Windows 365 / AVD client (MSIX). Installed machine-wide: every user gets it at their next sign-in. Uninstall removes it for all users.'
    }
    @{
        Name     = 'Git'
        Category = 'Development'
        VersionOf = @{ Arp = 'Git' }
        Detect   = {
            # DisplayName is EXACTLY 'Git' -- matched exactly on purpose.
            # A 'Git*' wildcard would also hit GitHub CLI, GitHub
            # Desktop, or GitKraken if present.
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -eq 'Git' })
        }
        Install   = @{ Engine = 'Winget'; Id = 'Git.Git' }
        # Registry engine: Git is Inno Setup, and the Inno-first tier runs
        # unins000.exe /VERYSILENT (winget would use the /SILENT quiet
        # string, which shows a progress window -- same as VS Code).
        Uninstall = @{ Engine = 'Registry'; DisplayNameLike = 'Git' }
        Notes     = 'Git for Windows (Inno Setup; machine-wide).'
    }
    @{
        Name     = 'GitHub CLI'
        Category = 'Development'
        VersionOf = @{ Arp = 'GitHub CLI' }
        Detect   = {
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -eq 'GitHub CLI' })
        }
        Install   = @{ Engine = 'Winget'; Id = 'GitHub.cli' }
        Uninstall = @{ Engine = 'Winget'; Id = 'GitHub.cli' }
        Notes     = 'The gh command-line tool (MSI; machine-wide).'
    }
    @{
        Name     = 'Node.js'
        Category = 'Development'
        VersionOf = @{ Arp = 'Node.js' }
        # Update goes to the newest LTS by default (Aaron's call: an
        # update means the latest version, 24 -> 26 included). The
        # version dropdown also offers the newer builds of the INSTALLED
        # major line (24.x), which winget publishes under a separate id.
        VersionSources = @({ Get-NodeLineId })
        Detect   = {
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -eq 'Node.js' })
        }
        # LTS channel on purpose: it is what production tooling targets
        # and receives fixes the longest. For the 'current' channel,
        # change the Id to OpenJS.NodeJS (both register ARP 'Node.js').
        Install   = @{ Engine = 'Winget'; Id = 'OpenJS.NodeJS.LTS' }
        # Uninstall by the MSI's own registration, not by winget id:
        # winget files an installed Node under its versioned id, so
        # 'uninstall --id OpenJS.NodeJS.LTS' finds nothing once the LTS
        # line has moved on (same matching problem as updates).
        Uninstall = @{ Engine = 'MsiRegistry'; DisplayNameLike = 'Node.js' }
        Notes     = 'Node.js LTS (MSI; machine-wide). Includes npm.'
    }
    @{
        Name     = 'Visual C++ Redistributables'
        MethodName = 'winget'
        Category = 'Runtimes'
        # Shown version = the unified 2015+ runtime (x64), the one that
        # actually moves; the older runtimes are frozen.
        VersionOf = @{ Arp = @('Microsoft Visual C++ 20??-20?? Redistributable (x64)*', 'Microsoft Visual C++ v14*x64*') }
        LatestId  = 'Microsoft.VCRedist.2015+.x64'
        # The full set still in active use on Windows 10/11: 2010, 2012,
        # 2013 and the unified 2015+ (2015-2022), each in x64 AND x86 --
        # eight packages behind one checkbox. 2005/2008 are end-of-life
        # (no security fixes) and deliberately excluded. Detection is
        # satisfied only when ALL eight are present. ARP naming differs
        # by era: 2010 is 'Visual C++ 2010  x64 Redistributable' (no
        # parentheses), 2012/2013 are 'Redistributable (x64)', 2015+ is
        # range-named ('2015-2022'), hence the per-version patterns.
        Detect   = {
            $arp = Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue
            $names = @($arp | ForEach-Object { $_.DisplayName } | Where-Object { $_ })
            # Each slot lists the acceptable name(s) for one runtime --
            # ANY match satisfies that slot. The unified 2015+ runtime
            # has TWO naming generations: range-named ('2015-2022') on
            # older installs, and 'v14'-named on current ones (CONFIRMED:
            # a fresh 14.52 install failed the range pattern).
            $slots = @(
                @('Microsoft Visual C++ 2010*x64*'),
                @('Microsoft Visual C++ 2010*x86*'),
                @('Microsoft Visual C++ 2012 Redistributable (x64)*'),
                @('Microsoft Visual C++ 2012 Redistributable (x86)*'),
                @('Microsoft Visual C++ 2013 Redistributable (x64)*'),
                @('Microsoft Visual C++ 2013 Redistributable (x86)*'),
                @('Microsoft Visual C++ 20??-20?? Redistributable (x64)*', 'Microsoft Visual C++ v14*x64*'),
                @('Microsoft Visual C++ 20??-20?? Redistributable (x86)*', 'Microsoft Visual C++ v14*x86*')
            )
            $all = $true
            foreach ($slot in $slots) {
                $hit = $false
                foreach ($p in $slot) {
                    if ($names | Where-Object { $_ -like $p }) { $hit = $true; break }
                }
                if (-not $hit) { $all = $false; break }
            }
            $all
        }
        # No --scope machine here: the older redists' winget manifests do
        # not declare a scope (they are machine-wide by nature), and the
        # flag would risk NO_APPLICABLE_INSTALLER refusals.
        Install   = @{ Engine = 'Custom'; Script = {
            param($Context)
            $winget = Resolve-WinGet
            if (-not $winget) { & $Context.Log 'winget.exe could not be located.' 'ERROR'; return }
            $mode = if ($Context.Interactive) { '--interactive' } else { '--silent --disable-interactivity' }
            # Repair: --force makes winget reinstall each redist instead
            # of no-opping on 'already installed'.
            if ($Context.Action -eq 'Repair') { $mode = "--force $mode" }
            $ids = @('Microsoft.VCRedist.2010.x64', 'Microsoft.VCRedist.2010.x86',
                     'Microsoft.VCRedist.2012.x64', 'Microsoft.VCRedist.2012.x86',
                     'Microsoft.VCRedist.2013.x64', 'Microsoft.VCRedist.2013.x86',
                     'Microsoft.VCRedist.2015+.x64', 'Microsoft.VCRedist.2015+.x86')
            foreach ($id in $ids) {
                $code = Invoke-ProcessStep -FilePath $winget -Arguments "install --id $id -e $mode --accept-source-agreements --accept-package-agreements --source winget"
                if ($null -ne $code) { & $Context.Log "winget exit code (${id}): $code" }
            }
        } }
        Uninstall = @{ Engine = 'Custom'; Script = {
            param($Context)
            $winget = Resolve-WinGet
            if (-not $winget) { & $Context.Log 'winget.exe could not be located.' 'ERROR'; return }
            $mode = if ($Context.Interactive) { '--interactive' } else { '--silent --disable-interactivity' }
            $ids = @('Microsoft.VCRedist.2010.x64', 'Microsoft.VCRedist.2010.x86',
                     'Microsoft.VCRedist.2012.x64', 'Microsoft.VCRedist.2012.x86',
                     'Microsoft.VCRedist.2013.x64', 'Microsoft.VCRedist.2013.x86',
                     'Microsoft.VCRedist.2015+.x64', 'Microsoft.VCRedist.2015+.x86')
            foreach ($id in $ids) {
                $code = Invoke-ProcessStep -FilePath $winget -Arguments "uninstall --id $id -e $mode --accept-source-agreements"
                if ($null -ne $code) { & $Context.Log "winget exit code (${id}): $code" }
            }
        } }
        Notes     = 'VC++ runtimes 2010/2012/2013/2015+, x64 AND x86 (eight packages). CAUTION on uninstall: shared dependencies -- removing them can break unrelated apps.'
    }
    @{
        Name     = '.NET Desktop Runtime 10'
        Category = 'Runtimes'
        VersionOf = @{ Arp = 'Microsoft Windows Desktop Runtime - 10.*' }
        # Version-specific on purpose: modern .NET majors are NOT
        # backward compatible (an app built for 8 cannot run on 10), so
        # this detects and manages major version 10 exactly. 10 is the
        # current LTS; an app demanding an older major gets its own
        # entry if that day comes. OSDCloud deployments preinstall this
        # (DCU needs it) -- this entry is for every other machine.
        Detect   = {
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -like 'Microsoft Windows Desktop Runtime - 10.*' })
        }
        # No machine scope flag: Microsoft's runtime installers are
        # machine-wide by nature and their winget manifests may not
        # declare a scope (same reasoning as the VC++ entry).
        Install   = @{ Engine = 'Winget'; Id = 'Microsoft.DotNet.DesktopRuntime.10'; MachineScope = $false }
        Uninstall = @{ Engine = 'Winget'; Id = 'Microsoft.DotNet.DesktopRuntime.10' }
        Notes     = '.NET Desktop Runtime 10 (current LTS; needed by DCU among others). CAUTION on uninstall: a shared dependency.'
    }
    @{
        Name     = 'Java (Temurin JRE)'
        Category = 'Runtimes'
        VersionOf = @{ Arp = 'Eclipse Temurin JRE*25*' }
        # Eclipse Temurin, NOT Oracle, on purpose (Aaron's call,
        # 2026-11-18): Oracle's JRE carries commercial licensing;
        # Temurin is the free OpenJDK build and functionally equivalent
        # for running Java apps. Major 25 = current LTS; if an app
        # demands an older major, change both Ids (and the Detect
        # pattern) to that major, or add a second entry -- Java majors
        # coexist.
        Detect   = {
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -like 'Eclipse Temurin JRE*25*' })
        }
        Install   = @{ Engine = 'Winget'; Id = 'EclipseAdoptium.Temurin.25.JRE' }
        Uninstall = @{ Engine = 'Winget'; Id = 'EclipseAdoptium.Temurin.25.JRE' }
        Notes     = 'Eclipse Temurin JRE 25 (free OpenJDK build; MSI, machine-wide). Runs Java apps without Oracle licensing.'
    }
    @{
        Name     = 'Logi Options+'
        Category = 'Utilities'
        VersionOf = @{ Arp = 'Logi Options+*' }
        # 'Logi Options+*' ONLY -- never 'Logitech Options*', which would
        # false-positive on the legacy 'Logitech Options' app.
        Detect   = {
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -like 'Logi Options+*' })
        }
        # No machine-scope flag: Logitech's winget manifest declares no
        # scope (the installer is machine-wide by nature), and asking for
        # one risks NO_APPLICABLE_INSTALLER. NOTE: an ONLINE installer --
        # it downloads its real payload during install, so it needs
        # internet and is slower than its download size suggests.
        Install   = @{ Engine = 'Winget'; Id = 'Logitech.OptionsPlus'; MachineScope = $false }
        Uninstall = @{ Engine = 'Winget'; Id = 'Logitech.OptionsPlus' }
        Notes     = 'Logitech mouse/keyboard software. Online installer (needs internet). Not expected to work as SYSTEM.'
    }
    @{
        Name     = 'Claude'
        MethodName = 'Anthropic MSIX'
        Category = 'Utilities'
        VersionOf = @{ Appx = @('Claude') }
        # Anthropic's official enterprise method, not winget: Claude
        # Desktop is an MSIX (package name exactly 'Claude'), per-user by
        # nature; the supported machine-wide install is PROVISIONING the
        # MSIX (Add-AppxProvisionedPackage), which gives it to every user
        # at their next sign-in. Evergreen URL redirects to the newest
        # build. The app self-updates (~every 4 hours), so it is not in
        # this tool's update path by design.
        Detect   = {
            [bool]((Get-AppxPackage -AllUsers -Name 'Claude' -ErrorAction SilentlyContinue) -or
                   (Get-ProvisionedPackages |
                       Where-Object { $_.DisplayName -eq 'Claude' }))
        }
        Install   = @{ Engine = 'Custom'; Script = {
            param($Context)
            $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
            $url = "https://claude.ai/api/desktop/win32/$arch/msix/latest/redirect"
            if (-not (Test-Path $Context.StageDir)) { New-Item -Path $Context.StageDir -ItemType Directory -Force | Out-Null }
            $msix = Join-Path $Context.StageDir 'Claude.msix'
            try {
                Invoke-LoggedDownload -Url $url -OutFile $msix
            } catch {
                & $Context.Log "Download failed: $($_.Exception.Message)" 'ERROR'
                return
            }
            & $Context.Log "Provisioning Claude machine-wide (Anthropic's supported all-users method). It appears for each user at their next sign-in."
            try {
                Add-AppxProvisionedPackage -Online -PackagePath $msix -SkipLicense -Regions 'all' | Out-Null
            } catch {
                if ($Context.Action -eq 'Repair') {
                    # Claude self-updates, so a repair's freshly
                    # downloaded MSIX is often the SAME version already
                    # provisioned -- Windows refuses that re-provision.
                    # Not a failure: the package is present and current.
                    & $Context.Log "Re-provisioning was refused -- Claude is already provisioned at this version (it self-updates): $($_.Exception.Message)" 'WARN'
                } else {
                    & $Context.Log "Provisioning failed: $($_.Exception.Message)" 'ERROR'
                }
            }
            Remove-Item -LiteralPath $msix -Force -ErrorAction SilentlyContinue
        } }
        Uninstall = @{ Engine = 'Custom'; Script = {
            param($Context)
            & $Context.Log "Removing the Claude package for all users..."
            Get-AppxPackage -AllUsers -Name 'Claude' -ErrorAction SilentlyContinue |
                Remove-AppxPackage -AllUsers -ErrorAction SilentlyContinue
            $prov = Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -eq 'Claude' }
            if ($prov) {
                & $Context.Log "De-provisioning Claude so new user profiles do not receive it..."
                $prov | Remove-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Out-Null
            }
        } }
        Notes     = 'Claude Desktop (MSIX). Install provisions it machine-wide -- users get it at next sign-in. Self-updates. Cowork additionally needs the Virtual Machine Platform Windows feature.'
    }
    @{
        Name     = 'Adobe Acrobat Reader'
        Category = 'Utilities'
        VersionOf = @{ ProductCodes = @('{AC76BA86-1033-FF00-7760-BC15014EA700}', '{AC76BA86-1033-1033-7760-BC15014EA700}') }
        # Detection by Reader's STABLE MSI product code, not DisplayName:
        # since Adobe unified the product line, Reader's ARP entry shows
        # 'Adobe Acrobat (64-bit)' -- the SAME name a licensed Acrobat
        # Pro carries -- so a name pattern would collide with the Acrobat
        # Pro entry. Adobe keeps this GUID constant across 64-bit Reader
        # versions.
        Detect   = {
            # Exact GUIDs, not a wildcard: Acrobat Pro lives in the same
            # GUID family with a different language field, so a pattern
            # would re-create the name collision. FF00 = current 64-bit
            # MUI build (CONFIRMED on WSTEST001); 1033 = older
            # single-language builds.
            $guids = @(
                '{AC76BA86-1033-FF00-7760-BC15014EA700}',
                '{AC76BA86-1033-1033-7760-BC15014EA700}'
            )
            $found = $false
            foreach ($g in $guids) {
                if ((Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$g") -or
                    (Test-Path "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\$g")) { $found = $true; break }
            }
            $found
        }
        Install   = @{ Engine = 'Winget'; Id = 'Adobe.Acrobat.Reader.64-bit' }
        Uninstall = @{ Engine = 'Winget'; Id = 'Adobe.Acrobat.Reader.64-bit' }
        Notes     = 'Free PDF reader (MSI; machine-wide). Not the licensed Acrobat Pro -- that is a separate entry.'
    }
    @{
        Name     = 'Dell Command Update'
        Category = 'Utilities'
        VersionOf = @{ Arp = 'Dell Command | Update*' }
        # 'Dell Command | Update*' covers both ARP spellings (classic and
        # 'for Windows Universal') without matching other Dell Command
        # tools (Monitor, Configure...). The pipe is literal in -like.
        Detect   = {
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -like 'Dell Command | Update*' })
        }
        # The 'Universal' id is the maintained 5.x line. No machine-scope
        # flag (Dell's manifest declares no scope; the installer is
        # machine-wide by nature). Needs .NET Desktop Runtime 10 -- its
        # own entry under Runtimes. Dell hardware only: the installer
        # refuses non-Dell machines, which the log will show plainly.
        Install   = @{ Engine = 'Winget'; Id = 'Dell.CommandUpdate.Universal'; MachineScope = $false }
        Uninstall = @{ Engine = 'Winget'; Id = 'Dell.CommandUpdate.Universal' }
        Notes     = 'Dell driver/BIOS updater. Preinstalled by OSDCloud deployments -- this entry is for every other Dell. Requires .NET Desktop Runtime 10.'
    }
    @{
        Name     = 'Office (Microsoft 365)'
        Category = 'Microsoft Office'
        VersionOf = @{ Arp = '*Microsoft 365 Apps*' }
        # ARP shows 'Microsoft 365 Apps for business - en-us'. The 'Apps'
        # word is in the pattern so unrelated 'Microsoft 365 ...' entries
        # (Copilot etc.) never match.
        Detect   = {
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -like '*Microsoft 365 Apps*' })
        }
        # O365BusinessRetail = Microsoft 365 Apps for business (v1-
        # confirmed tier). No Channel = ODT's default (Current).
        Install   = @{ Engine = 'Odt'; ProductId = 'O365BusinessRetail' }
        Uninstall = @{ Engine = 'Odt'; ProductId = 'O365BusinessRetail' }
        Notes     = 'Microsoft 365 Apps for business via the Office Deployment Tool. 10-20+ min installs are normal. Do not mix with Office 2021 on one machine -- pick one.'
    }
    @{
        Name     = 'Office Suite 2021'
        Category = 'Microsoft Office'
        VersionOf = @{ Arp = '*Office LTSC*2021*' }
        # ARP shows 'Microsoft Office LTSC Professional Plus 2021 -
        # en-us'; the two-wildcard pattern covers Standard too. (v1's
        # '*Office LTSC 2021*' pattern never matched this contiguously --
        # its post-install verification was silently falling through.)
        Detect   = {
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -like '*Office LTSC*2021*' })
        }
        # v1-confirmed: ProPlus2021Volume under PerpetualVL2021. The
        # generated config requests ONLY Office -- Project and Visio are
        # their own entries, selectable independently.
        Install   = @{ Engine = 'Odt'; ProductId = 'ProPlus2021Volume'; Channel = 'PerpetualVL2021' }
        Uninstall = @{ Engine = 'Odt'; ProductId = 'ProPlus2021Volume' }
        Notes     = 'Office LTSC Professional Plus 2021 (volume license) via the Office Deployment Tool. 10-20+ min installs are normal. Do not mix with Microsoft 365 on one machine -- pick one.'
    }
    @{
        Name     = 'Project Professional 2021'
        Category = 'Microsoft Office'
        VersionOf = @{ Arp = '*Microsoft Project*' }
        # Per Microsoft, Project/Visio are separate products from Office
        # and coexist with either Office track with no known conflict
        # (v1-documented) -- no mutual-exclusion caution needed here.
        Detect   = {
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -like '*Microsoft Project*' })
        }
        Install   = @{ Engine = 'Odt'; ProductId = 'ProjectPro2021Volume'; Channel = 'PerpetualVL2021' }
        Uninstall = @{ Engine = 'Odt'; ProductId = 'ProjectPro2021Volume' }
        Notes     = 'Project Professional 2021 (volume license) via the Office Deployment Tool. Coexists with either Office track.'
    }
    @{
        Name     = 'Visio Professional 2021'
        Category = 'Microsoft Office'
        VersionOf = @{ Arp = '*Microsoft Visio*' }
        Detect   = {
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -like '*Microsoft Visio*' })
        }
        Install   = @{ Engine = 'Odt'; ProductId = 'VisioPro2021Volume'; Channel = 'PerpetualVL2021' }
        Uninstall = @{ Engine = 'Odt'; ProductId = 'VisioPro2021Volume' }
        Notes     = 'Visio LTSC Professional 2021 (volume license) via the Office Deployment Tool. Coexists with either Office track.'
    }
    @{
        Name     = 'Outlook Classic'
        Category = 'Microsoft Office'
        VersionOf = @{ Arp = '*Microsoft Outlook*' }
        # Odt engine, NOT v1's share-hosted exe: that exe was Microsoft's
        # per-app C2R web installer (OfficeSetup.exe renamed), which
        # installs the ODT product OutlookRetail on the Current channel
        # -- the same thing this entry requests directly, gaining a real
        # uninstall and the cached-setup share-free removal. Detection
        # matches the standalone ARP entry only: the Outlook inside an
        # Office suite registers no separate entry, and the NEW Outlook
        # is an MSIX package that never appears in ARP.
        Detect   = {
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -like '*Microsoft Outlook*' })
        }
        Install   = @{ Engine = 'Odt'; ProductId = 'OutlookRetail' }
        Uninstall = @{ Engine = 'Odt'; ProductId = 'OutlookRetail' }
        Notes     = 'Classic (desktop) Outlook, standalone, via the Office Deployment Tool. Activates with the user''s Microsoft 365 license.'
    }
    @{
        Name     = 'ConnectWise Automate Agent'
        Category = 'Agents'
        VersionOf = {
            $exe = Join-Path $env:windir 'LTSvc\LTSvc.exe'
            if (Test-Path -LiteralPath $exe) { (Get-Item -LiteralPath $exe).VersionInfo.ProductVersion }
        }
        # Variants: one Automate SITE per subfolder of AllConnectWiseAgents,
        # each holding that site's Agent_Install.msi + Agent_Install.mst
        # (the TRANSFORM carries the site config -- both are required).
        # The dropdown list is DISCOVERED from the subfolder names, so
        # adding a site = adding a folder. 'Uninstaller' is the shared
        # generic-uninstaller folder, not a site -- excluded.
        Variants = @{
            Label        = 'Site'
            Default      = 'New PCs'
            # Proceed double-checks when the agent is being installed
            # with the default site still selected (profiles pre-select
            # it, and a tech can forget to pick the real site).
            WarnOnDefault = $true
            # Seed: site names shown in the dropdown even before the
            # share is reachable (no credentials yet) -- the folder names
            # exactly as of 2026-11-19. The dropdown also auto-merges
            # anything newly discovered on the share the moment
            # credentials are provided, on Rescan, and on every return
            # to the menu, so a NEW site folder needs no edit here.
            Seed         = @(
                'New PCs',
                'AB1 - NAPC',
                'Azure',
                'CA1',
                'CA2 - DYNATRAC',
                'CA3 - ICON',
                'CA4 - LASERTECH',
                'CA5 - Carli',
                'CA6 - COGNITO',
                'COLO',
                'FL1 - BPH',
                'IA1 - EVO',
                'ID1 - Van Compass',
                'KY1',
                'MN1 - Zumbrota',
                'NC1 - ECGS',
                'NV1 - Adams Driveshaft',
                'Remote Users',
                'TX1',
                'WA1 - RANDYS HQ',
                'WA2 - TRC'
            )
            DiscoverFrom = '\\svazdfs001\systems$\Software\ConnectWise\AllConnectWiseAgents'
            Exclude      = @('Uninstaller')
        }
        # Detection by the agent's SERVICE (LTService), not ARP: it is
        # the agent's real footprint and survives ARP naming drift.
        Detect   = {
            [bool](Get-Service -Name 'LTService' -ErrorAction SilentlyContinue)
        }
        Install   = @{ Engine = 'Custom'; NeedsShare = $true; Script = {
            param($Context)
            $site = if ($Context.Variant) { [string]$Context.Variant } else { 'New PCs' }
            $bases = @(
                '\\svazdfs001\systems$\Software\ConnectWise\AllConnectWiseAgents',
                '\\10.1.0.5\systems$\Software\ConnectWise\AllConnectWiseAgents'
            )
            $base = $null
            foreach ($b in $bases) {
                if (Test-Path -LiteralPath (Join-Path $b $site) -ErrorAction SilentlyContinue) { $base = $b; break }
            }
            if (-not $base) {
                & $Context.Log "Could not reach the '$site' agent folder on the share. Checked under: $($bases -join ', ')" 'ERROR'
                return
            }
            $dir = Join-Path $base $site
            $msi = Join-Path $dir 'Agent_Install.msi'
            $mst = Join-Path $dir 'Agent_Install.mst'
            if (-not (Test-Path -LiteralPath $msi) -or -not (Test-Path -LiteralPath $mst)) {
                & $Context.Log "The '$site' folder is missing Agent_Install.msi and/or Agent_Install.mst ($dir)." 'ERROR'
                return
            }
            & $Context.Log "Installing the Automate agent for site '$site' (MSI + site transform)."
            if (-not (Test-Path $Context.StageDir)) { New-Item -Path $Context.StageDir -ItemType Directory -Force | Out-Null }
            $localMsi = Join-Path $Context.StageDir 'Agent_Install.msi'
            $localMst = Join-Path $Context.StageDir 'Agent_Install.mst'
            Copy-Item -LiteralPath $msi -Destination $localMsi -Force
            Copy-Item -LiteralPath $mst -Destination $localMst -Force
            $quiet = if ($Context.Interactive) { '' } else { '/qn ' }
            # CONFIRMED twice on freshly imaged PCs (Standard profile):
            # the agent MSI fails with 1603 a few seconds in when it runs
            # straight after the other installs, and succeeds when run
            # again by itself minutes later. 1603 alone says nothing, so
            # each attempt writes a verbose installer log; on a failure
            # the reason is copied into the run log (the verbose log
            # itself is deleted -- it would contain the site transform's
            # server password). A 1603 is then tried once more after a
            # 90-second wait.
            $msiLog = Join-Path $Context.StageDir 'Agent_Install-msi.log'
            for ($attempt = 1; $attempt -le 2; $attempt++) {
                Remove-Item -LiteralPath $msiLog -Force -ErrorAction SilentlyContinue
                $code = Invoke-ProcessStep -FilePath 'msiexec.exe' -Arguments "/i `"$localMsi`" TRANSFORMS=`"$localMst`" $quiet/norestart /L*v `"$msiLog`""
                if ($null -ne $code) { & $Context.Log "msiexec exit code: $code" }
                if ($code -ne 1603) { break }
                Write-MsiFailureExcerpt -Path $msiLog
                if ($attempt -eq 1) {
                    & $Context.Log "The agent installer failed with 1603. This has cleared by itself on a second run before, so waiting 90 seconds and trying once more." 'WARN'
                    Start-Sleep -Seconds 90
                }
            }
            Remove-Item -LiteralPath $msiLog -Force -ErrorAction SilentlyContinue

            # Cache the share's GENERIC uninstaller now, while we have
            # share access, so a later agent removal needs no share or
            # credentials (same idea as the cached ODT setup.exe).
            try {
                $unDir = Join-Path $Context.StageDir 'CWAgentUninstaller'
                if (-not (Test-Path $unDir)) { New-Item -Path $unDir -ItemType Directory -Force | Out-Null }
                foreach ($f in @('Uninstall.exe', 'Uninstall.exe.config')) {
                    Copy-Item -LiteralPath (Join-Path (Join-Path $base 'Uninstaller') $f) -Destination (Join-Path $unDir $f) -Force -ErrorAction Stop
                }
                & $Context.Log "Cached the generic agent uninstaller locally for share-free removals."
            } catch {
                & $Context.Log "Could not cache the generic uninstaller ($($_.Exception.Message)) -- a later uninstall will fetch it from the share instead." 'WARN'
            }
        } }
        # Generic uninstaller (site-independent), cached at install time;
        # the share is only needed when the cache is missing.
        Uninstall = @{ Engine = 'Custom'; NeedsShare = $true; SkipShareIfPresent = "$env:ProgramData\RWW\AppsDeploy\Stage\CWAgentUninstaller\Uninstall.exe"; Script = {
            param($Context)
            $unDir = Join-Path $Context.StageDir 'CWAgentUninstaller'
            $exe = Join-Path $unDir 'Uninstall.exe'
            if (Test-Path -LiteralPath $exe) {
                & $Context.Log "Using the locally cached generic agent uninstaller -- no share access needed."
            } else {
                $bases = @(
                    '\\svazdfs001\systems$\Software\ConnectWise\AllConnectWiseAgents\Uninstaller',
                    '\\10.1.0.5\systems$\Software\ConnectWise\AllConnectWiseAgents\Uninstaller'
                )
                $src = $null
                foreach ($b in $bases) {
                    if (Test-Path -LiteralPath (Join-Path $b 'Uninstall.exe') -ErrorAction SilentlyContinue) { $src = $b; break }
                }
                if (-not $src) {
                    & $Context.Log "No cached uninstaller and the share's Uninstaller folder is unreachable. Checked: $($bases -join ', ')" 'ERROR'
                    return
                }
                if (-not (Test-Path $unDir)) { New-Item -Path $unDir -ItemType Directory -Force | Out-Null }
                foreach ($f in @('Uninstall.exe', 'Uninstall.exe.config')) {
                    Copy-Item -LiteralPath (Join-Path $src $f) -Destination (Join-Path $unDir $f) -Force
                }
                & $Context.Log "Fetched the generic agent uninstaller from the share (and cached it)."
            }
            & $Context.Log "Running the generic Automate agent uninstaller (removes any site's agent)."
            $code = Invoke-ProcessStep -FilePath $exe -TimeoutSeconds 900
            if ($null -ne $code) { & $Context.Log "Uninstaller exit code: $code" }
        } }
        Notes     = 'RMM agent; the Site dropdown picks which Automate site this machine reports to. CAUTION: uninstalling it from Backstage cuts your own remote session. Decommissioned PCs must ALSO be deleted in the Automate console to free the seat.'
    }
    @{
        Name     = 'ZAC'
        Category = 'Communications'
        VersionOf = @{ Arp = 'ZAC' }
        # DisplayName is EXACTLY 'ZAC' (confirmed on a real machine), and
        # modern ZAC registers as an MSI (MsiExec /I{GUID}) -- the v1-era
        # NSIS/Inno guesswork no longer applies.
        Detect   = {
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -eq 'ZAC' })
        }
        # Zultys maintains the winget manifest themselves, same-day with
        # releases, pulling from their own mirror (mirror.zultys.biz) --
        # so Winget install IS 'always the newest ZAC from Zultys', with
        # hash verification, and no version-frozen URL lives here.
        Install   = @{ Engine = 'Winget'; Id = 'Zultys.ZAC' }
        # MsiRegistry, not winget: the product code changes per version,
        # and winget's correlation of a non-winget-installed ZAC is not
        # trusted; the registry lookup finds whatever GUID is current.
        Uninstall = @{ Engine = 'MsiRegistry'; DisplayNameLike = 'ZAC' }
        Notes     = 'Zultys softphone. v1''s chronic ZAC failures were exit-code lies from its installer -- this tool''s detection-based verification is immune to those.'
    }
    @{
        Name     = 'Adobe Acrobat Pro'
        Category = 'Utilities'
        VersionOf = @{ ProductCodes = @('{AC76BA86-1033-FFFF-7760-BC15014EA700}') }
        # GUID-keyed, like the Reader entry: Pro and Reader BOTH display
        # 'Adobe Acrobat (64-bit)', but Pro's product code uses FFFF in
        # the language field (CONFIRMED on a licensed RWW machine) where
        # Reader's MUI build uses FF00. Each entry only ever sees itself.
        Detect   = {
            (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{AC76BA86-1033-FFFF-7760-BC15014EA700}') -or
            (Test-Path 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\{AC76BA86-1033-FFFF-7760-BC15014EA700}')
        }
        # Named-user licensing: this installs Adobe's standard 64-bit Pro
        # build; the user signs in with their licensed Adobe ID to
        # activate. No Admin Console package to host or keep updated.
        Install   = @{ Engine = 'Winget'; Id = 'Adobe.Acrobat.Pro' }
        # ProductCode-precise uninstall: a DisplayName lookup could grab
        # Reader's entry instead (same name).
        Uninstall = @{ Engine = 'MsiRegistry'; ProductCode = '{AC76BA86-1033-FFFF-7760-BC15014EA700}' }
        Notes     = 'Licensed Acrobat (named-user). Users sign in with their Adobe ID to activate. Not the free Reader -- that is a separate entry.'
    }
    @{
        Name     = 'MXAdmin'
        MethodName = 'RANDYS MX'
        Category = 'Communications'
        VersionOf = @{ Arp = 'MXAdmin*' }
        # DisplayName confirmed: 'MXAdmin version 19.0.20' (Inno Setup --
        # its unins000.exe under Program Files (x86)\Zultys is the one
        # that confused v1's ZAC work).
        Detect   = {
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -like 'MXAdmin*' })
        }
        # Downloaded from RANDYS' OWN MX (randysww.mxvirtual.com), which
        # always serves the MXAdmin build matching the PBX's current
        # release -- self-updating with every MX update, and a version
        # mismatch is impossible. (Deliberately NOT a third-party MX's
        # googleable link.) Inno installer: /VERYSILENT etc. when silent.
        Install   = @{ Engine = 'Custom'; Script = {
            param($Context)
            $url = 'https://randysww.mxvirtual.com/admin_setup.exe'
            if (-not (Test-Path $Context.StageDir)) { New-Item -Path $Context.StageDir -ItemType Directory -Force | Out-Null }
            $exe = Join-Path $Context.StageDir 'mxadmin_setup.exe'
            try {
                Invoke-LoggedDownload -Url $url -OutFile $exe
            } catch {
                & $Context.Log "Download failed: $($_.Exception.Message)" 'ERROR'
                return
            }
            # Sanity: a real Windows executable, not an error page
            # (standing rule for direct downloads).
            $fi = Get-Item -LiteralPath $exe
            $sig = New-Object byte[] 2
            $fs = [System.IO.File]::OpenRead($exe)
            try { [void]$fs.Read($sig, 0, 2) } finally { $fs.Close() }
            if ($fi.Length -lt 1MB -or $sig[0] -ne 0x4D -or $sig[1] -ne 0x5A) {
                & $Context.Log "The downloaded file is NOT a valid Windows executable (size $([math]::Round($fi.Length/1MB,1)) MB) -- the MX may have returned an error page." 'ERROR'
                Remove-Item -LiteralPath $exe -Force -ErrorAction SilentlyContinue
                return
            }
            $args = if ($Context.Interactive) { '' } else { '/VERYSILENT /NORESTART /SUPPRESSMSGBOXES' }
            $code = Invoke-ProcessStep -FilePath $exe -Arguments $args
            if ($null -ne $code) { & $Context.Log "MXAdmin installer exit code: $code" }
        } }
        Uninstall = @{ Engine = 'Registry'; DisplayNameLike = 'MXAdmin*' }
        Notes     = 'Zultys MX administration console. Downloads from RANDYS'' own MX (randysww.mxvirtual.com), so it always matches the PBX''s release.'
    }
    @{
        Name     = 'Cisco Secure Client (VPN)'
        Category = 'Agents'
        VersionOf = @{ Arp = 'Cisco Secure Client - AnyConnect VPN*' }
        # PRESENCE detection, deliberately different from the SecureConnect
        # README's health check (profile + service RUNNING): a stopped
        # service would make an installed client read 'not installed' in
        # the menu. Presence = the RWW profile exists AND the VPN agent
        # service exists; the install bundle restarts the service anyway.
        Detect   = {
            $profilePath = 'C:\ProgramData\Cisco\Cisco Secure Client\VPN\Profile\RWW-SecureConnect-VpnProfile.xml'
            [bool]((Test-Path -LiteralPath $profilePath -ErrorAction SilentlyContinue) -and
                   (Get-Service -Name 'csc_vpnagent' -ErrorAction SilentlyContinue))
        }
        # The install artifact is RWW's own prebuilt SecureConnect SFX
        # bundle (from the private SecureConnect repo, hosted on the
        # share): it self-extracts silently and internally runs msiexec
        # /quiet with 1618 retry, drops the RWW VPN profile XML, and
        # restarts csc_vpnagent -- so this wrapper stays thin on purpose.
        # The bundle writes its own logs to C:\Windows\Logs\
        # SecureConnect-OnDemand*.log.
        Install   = @{ Engine = 'Custom'; NeedsShare = $true; Script = {
            param($Context)
            $bases = @(
                '\\svazdfs001\systems$\Software\CiscoSecureClient',
                '\\10.1.0.5\systems$\Software\CiscoSecureClient'
            )
            $src = $null
            foreach ($b in $bases) {
                if (Test-Path -LiteralPath (Join-Path $b 'SecureConnect-VPN-Install.exe') -ErrorAction SilentlyContinue) { $src = $b; break }
            }
            if (-not $src) {
                & $Context.Log "Could not reach SecureConnect-VPN-Install.exe on the share. Checked: $($bases -join ', ')" 'ERROR'
                return
            }
            if (-not (Test-Path $Context.StageDir)) { New-Item -Path $Context.StageDir -ItemType Directory -Force | Out-Null }
            $exe = Join-Path $Context.StageDir 'SecureConnect-VPN-Install.exe'
            Copy-Item -LiteralPath (Join-Path $src 'SecureConnect-VPN-Install.exe') -Destination $exe -Force
            & $Context.Log "Running the SecureConnect bundle (silent; installs the VPN core, drops the RWW profile, restarts the agent -- its own logs land in C:\Windows\Logs)."
            $code = Invoke-ProcessStep -FilePath $exe -TimeoutSeconds 600
            if ($null -ne $code) { & $Context.Log "Bundle exit code: $code" }
        } }
        # Core VPN module uninstalls as a normal MSI; the precise ARP name
        # matters because every Cisco module registers its own
        # similarly-named entry. The leftover profile XML is harmless and
        # gets refreshed by the next install.
        Uninstall = @{ Engine = 'MsiRegistry'; DisplayNameLike = 'Cisco Secure Client - AnyConnect VPN*' }
        Notes     = 'Core VPN only (Umbrella lapsed). Installs RWW''s prebuilt SecureConnect bundle: client + RWW VPN profile in one step.'
    }
    @{
        Name     = 'SentinelOne Agent'
        Category = 'Agents'
        VersionOf = @{ Arp = 'Sentinel*' }
        # The agent's service is the stable signal; its program folder is
        # the backstop.
        Detect   = {
            if (Get-Service -Name 'SentinelAgent' -ErrorAction SilentlyContinue) { return $true }
            [bool](Get-ChildItem -Path (Join-Path $env:ProgramFiles 'SentinelOne\Sentinel Agent *') -Directory -ErrorAction SilentlyContinue)
        }
        # RANDYS's SentinelOne installer from the share, run with NO
        # arguments: that is how the team installs it by hand (from the
        # Automate toolbox as SYSTEM), and it enrols the agent with no
        # input. CONFIRMED on WSRMTEXC028: passing the standard
        # '-t <token> -q' switches makes this EXE stop on a 'Command
        # line option syntax error' box, so no switches and no site
        # token are used here.
        # The newest 'S1-Install-<version>.exe' in the folder is used, so
        # a newer agent only has to be dropped on the share.
        Install   = @{ Engine = 'Custom'; NeedsShare = $true; Script = {
            param($Context)
            $bases = @(
                '\\svazdfs001\systems$\Software\SentinelOne EDR\Windows EDR Installer',
                '\\10.1.0.5\systems$\Software\SentinelOne EDR\Windows EDR Installer'
            )
            $src = $null
            foreach ($b in $bases) {
                if (@(Get-ChildItem -LiteralPath $b -Filter 'S1-Install-*.exe' -File -ErrorAction SilentlyContinue).Count -gt 0) { $src = $b; break }
            }
            if (-not $src) {
                & $Context.Log "No 'S1-Install-*.exe' installer could be reached on the share. Checked: $($bases -join ', ')" 'ERROR'
                return
            }
            $installer = @(Get-ChildItem -LiteralPath $src -Filter 'S1-Install-*.exe' -File -ErrorAction SilentlyContinue) |
                Sort-Object { $m = [regex]::Match($_.BaseName, '\d+(\.\d+)+'); if ($m.Success) { [version]$m.Value } else { [version]'0.0' } } |
                Select-Object -Last 1
            & $Context.Log "Installer: $($installer.Name)"
            if (-not (Test-Path $Context.StageDir)) { New-Item -Path $Context.StageDir -ItemType Directory -Force | Out-Null }
            $exe = Join-Path $Context.StageDir $installer.Name
            Copy-Item -LiteralPath $installer.FullName -Destination $exe -Force
            $code = Invoke-ProcessStep -FilePath $exe -TimeoutSeconds 1800
            if ($null -ne $code) { & $Context.Log "SentinelOne installer exit code: $code" }
            if ($code -eq 12) {
                & $Context.Log "Exit code 12 from the SentinelOne installer usually means a restart is needed to finish." 'WARN'
                $script:RestartNeeded = $true
            }
        } }
        # Deliberately NOT removable from this tool. The agent is
        # protected by anti-tamper: a local uninstall needs that agent's
        # passphrase from the SentinelOne console, and an endpoint
        # protection agent should not disappear because a box was
        # unchecked. This step explains that and changes nothing, so it
        # reports as failed.
        Uninstall = @{ Engine = 'Custom'; Script = {
            param($Context)
            & $Context.Log "SentinelOne is not uninstalled by this tool. It is protected by anti-tamper: remove it from the SentinelOne console (or get the agent's passphrase there and uninstall by hand). Nothing was changed." 'ERROR'
        } }
        Notes     = 'Endpoint protection (EDR). Needed on every PC. Installs from the share and enrols in the RANDYS site; cannot be uninstalled from this tool.'
    }
    @{
        Name     = 'Microsoft Teams'
        MethodName = 'Microsoft bootstrapper'
        Category = 'Communications'
        # The 'new' Teams (work or school), installed the way Microsoft
        # documents for IT ('Bulk deploy the Microsoft Teams client' on
        # learn.microsoft.com): teamsbootstrapper.exe, a small Microsoft
        # tool that downloads the current Teams MSIX and PROVISIONS it,
        # so every user of the PC gets Teams, including users added
        # later. The consumer download (MSTeamsSetup.exe) only installs
        # for the account that runs it, which is no use from
        # .\administrator or Backstage, so it is not used here.
        # The bootstrapper always fetches Microsoft's current build and
        # Teams then updates itself: no 'latest' version, no Update
        # button.
        VersionOf = @{ Appx = 'MSTeams' }
        Detect   = {
            [bool]((Get-AppxPackage -AllUsers -Name 'MSTeams' -ErrorAction SilentlyContinue) -or
                   (Get-ProvisionedPackages | Where-Object { $_.DisplayName -eq 'MSTeams' }))
        }
        Install   = @{ Engine = 'Custom'; Script = {
            param($Context)
            if (-not (Test-Path $Context.StageDir)) { New-Item -Path $Context.StageDir -ItemType Directory -Force | Out-Null }
            $exe = Join-Path $Context.StageDir 'teamsbootstrapper.exe'
            try {
                # Microsoft's permanent link to the current bootstrapper.
                Invoke-LoggedDownload -Url 'https://go.microsoft.com/fwlink/?linkid=2243204&clcid=0x409' -OutFile $exe
            } catch {
                & $Context.Log "Could not download the Teams bootstrapper: $($_.Exception.Message)" 'ERROR'
                return
            }
            # It is about to run elevated: make sure it really is
            # Microsoft's file.
            $sig = Get-AuthenticodeSignature -FilePath $exe
            if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
                & $Context.Log "The downloaded bootstrapper is not validly signed by Microsoft (status: $($sig.Status)) -- not running it." 'ERROR'
                return
            }
            # -p = provision Teams for all users. It prints a one-line
            # success/failure result, which lands in this log.
            $code = Invoke-ProcessStep -FilePath $exe -Arguments '-p' -TimeoutSeconds 1800
            if ($null -ne $code) { & $Context.Log "Teams bootstrapper exit code: $code" }
        } }
        Uninstall = @{ Engine = 'Custom'; Script = {
            param($Context)
            # -x = Microsoft's de-provision. Then the same sweep the other
            # packaged apps get, so Teams is gone for every existing user
            # as well as for new ones.
            $exe = Join-Path $Context.StageDir 'teamsbootstrapper.exe'
            if (-not (Test-Path -LiteralPath $exe)) {
                try {
                    if (-not (Test-Path $Context.StageDir)) { New-Item -Path $Context.StageDir -ItemType Directory -Force | Out-Null }
                    Invoke-LoggedDownload -Url 'https://go.microsoft.com/fwlink/?linkid=2243204&clcid=0x409' -OutFile $exe
                } catch { & $Context.Log "Could not download the Teams bootstrapper ($($_.Exception.Message)); removing the package directly instead." 'WARN' }
            }
            if (Test-Path -LiteralPath $exe) {
                $sig = Get-AuthenticodeSignature -FilePath $exe
                if ($sig.Status -eq 'Valid' -and $sig.SignerCertificate.Subject -match 'O=Microsoft Corporation') {
                    $code = Invoke-ProcessStep -FilePath $exe -Arguments '-x' -TimeoutSeconds 900
                    if ($null -ne $code) { & $Context.Log "Teams bootstrapper exit code: $code" }
                } else {
                    & $Context.Log "The bootstrapper on disk is not validly signed by Microsoft -- not running it; removing the package directly instead." 'WARN'
                }
            }
            Get-Process -Name 'ms-teams' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
            Get-AppxPackage -AllUsers -Name 'MSTeams' -ErrorAction SilentlyContinue |
                Remove-AppxPackage -AllUsers -ErrorAction SilentlyContinue
            $prov = Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -eq 'MSTeams' }
            if ($prov) { $prov | Remove-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Out-Null }
        } }
        Notes     = 'Microsoft Teams (work or school), provisioned for every user of the PC with Microsoft''s own bootstrapper. Updates itself.'
    }
    @{
        Name     = 'FileZilla'
        Category = 'Utilities'
        # The FileZilla FTP client. Two install methods.
        # DEFAULT, 'Network share': RANDYS's own copy of the installer.
        # FileZilla's project does not allow third-party installers to
        # download from its servers (it has blocked winget before and
        # says redistributors must host the file themselves), and its
        # main download button serves a 'sponsored' installer that
        # carries bundled offers. So the plain installer is kept on the
        # share: from filezilla-project.org choose 'Show additional
        # download options' and save FileZilla_<version>_win64-setup.exe
        # into the folder below. The newest one there is used.
        # ALTERNATE, 'winget': the community package, for when it works.
        # The pattern below matches 'FileZilla 3.x' and the older
        # 'FileZilla Client 3.x', but not FileZilla Server or Pro.
        VersionOf = @{ Arp = 'FileZilla [0-9C]*' }
        Detect   = {
            [bool](Get-ItemProperty `
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -like 'FileZilla [0-9C]*' })
        }
        Install   = @{ Engine = 'Custom'; NeedsShare = $true; Script = {
            param($Context)
            $bases = @(
                '\\svazdfs001\systems$\Software\FileZilla',
                '\\10.1.0.5\systems$\Software\FileZilla'
            )
            $src = $null
            foreach ($b in $bases) {
                if (Test-Path -LiteralPath $b -ErrorAction SilentlyContinue) { $src = $b; break }
            }
            if (-not $src) {
                & $Context.Log "Could not reach the FileZilla folder on the share. Checked: $($bases -join ', ')" 'ERROR'
                return
            }
            # The plain installer only -- never the 'sponsored' build.
            $installer = @(Get-ChildItem -LiteralPath $src -Filter 'FileZilla_*_win64*setup*.exe' -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -notmatch '(?i)sponsored' }) |
                Sort-Object { $m = [regex]::Match($_.BaseName, '\d+(\.\d+)+'); if ($m.Success) { [version]$m.Value } else { [version]'0.0' } } |
                Select-Object -Last 1
            if (-not $installer) {
                & $Context.Log "No plain FileZilla installer (FileZilla_<version>_win64-setup.exe, not a 'sponsored' build) was found in $src. Download it from filezilla-project.org under 'Show additional download options' and save it there." 'ERROR'
                return
            }
            & $Context.Log "Installer: $($installer.Name)"
            if (-not (Test-Path $Context.StageDir)) { New-Item -Path $Context.StageDir -ItemType Directory -Force | Out-Null }
            $exe = Join-Path $Context.StageDir $installer.Name
            Copy-Item -LiteralPath $installer.FullName -Destination $exe -Force
            # NSIS installer: /S = silent, /user=all = install for every
            # user of the PC. With the wrench lit the wizard is shown.
            $instArgs = if ($Context.Interactive) { '' } else { '/S /user=all' }
            $code = Invoke-ProcessStep -FilePath $exe -Arguments $instArgs -TimeoutSeconds 900
            if ($null -ne $code) { & $Context.Log "FileZilla installer exit code: $code" }
        } }
        MethodName = 'Network share'
        Methods    = @(
            @{ Name = 'winget'; Install = @{ Engine = 'Winget'; Id = 'TimKosse.FileZilla.Client' } }
        )
        # FileZilla's own registered uninstaller (NSIS, /S).
        Uninstall = @{ Engine = 'Registry'; DisplayNameLike = 'FileZilla [0-9C]*' }
        Notes     = 'FTP / SFTP client. Installed from RANDYS''s copy of the plain installer on the share; FileZilla does not let other installers download from its servers.'
    }
    @{
        Name     = 'RPS and Reporting Center Shortcuts'
        Category = 'Utilities'
        # Not software: Remote Desktop (.rdp) shortcuts for RPS and the
        # Reporting Center, copied from the share to the PUBLIC desktop
        # so every user of the machine gets them. Every .rdp file in the
        # share folder is copied, so replacing a file there (say, after
        # a server rename) needs no change here as long as the names
        # still start with 'RPS' and 'Reporting Center'.
        # No VersionOf: there is no version to show.
        Detect   = {
            $desk = Join-Path $env:PUBLIC 'Desktop'
            [bool]((Get-ChildItem -LiteralPath $desk -Filter 'RPS*.rdp' -File -ErrorAction SilentlyContinue) -and
                   (Get-ChildItem -LiteralPath $desk -Filter 'Reporting Center*.rdp' -File -ErrorAction SilentlyContinue))
        }
        # Always copies with overwrite, so a repair (the wrench) refreshes
        # shortcuts that have gone stale.
        Install   = @{ Engine = 'Custom'; NeedsShare = $true; Script = {
            param($Context)
            $bases = @(
                '\\svazdfs001\systems$\Software\RPS-ReportingCenter',
                '\\10.1.0.5\systems$\Software\RPS-ReportingCenter'
            )
            $src = $null
            foreach ($b in $bases) {
                if (Test-Path -LiteralPath $b -ErrorAction SilentlyContinue) { $src = $b; break }
            }
            if (-not $src) {
                & $Context.Log "Could not reach the shortcut folder on the share. Checked: $($bases -join ', ')" 'ERROR'
                return
            }
            $files = @(Get-ChildItem -LiteralPath $src -Filter '*.rdp' -File -ErrorAction SilentlyContinue)
            if ($files.Count -eq 0) {
                & $Context.Log "No .rdp files were found in $src." 'ERROR'
                return
            }
            $desk = Join-Path $env:PUBLIC 'Desktop'
            if (-not (Test-Path -LiteralPath $desk)) { New-Item -Path $desk -ItemType Directory -Force | Out-Null }
            foreach ($f in $files) {
                try {
                    Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $desk $f.Name) -Force -ErrorAction Stop
                    & $Context.Log "Copied to the Public desktop: $($f.Name)"
                } catch {
                    & $Context.Log "Could not copy $($f.Name): $($_.Exception.Message)" 'ERROR'
                }
            }
        } }
        # Local only -- no share needed to remove them.
        Uninstall = @{ Engine = 'Custom'; Script = {
            param($Context)
            $desk = Join-Path $env:PUBLIC 'Desktop'
            foreach ($pattern in @('RPS*.rdp', 'Reporting Center*.rdp')) {
                foreach ($f in @(Get-ChildItem -LiteralPath $desk -Filter $pattern -File -ErrorAction SilentlyContinue)) {
                    try {
                        Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
                        & $Context.Log "Removed from the Public desktop: $($f.Name)"
                    } catch {
                        & $Context.Log "Could not remove $($f.Name): $($_.Exception.Message)" 'ERROR'
                    }
                }
            }
        } }
        Notes     = 'Remote Desktop shortcuts for RPS and the Reporting Center, on the Public desktop for every user. Needed on every PC.'
    }
)
