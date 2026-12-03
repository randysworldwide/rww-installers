<#
Vendor module: DELL.  Everything Dell-specific lives in this one file.
(How vendor modules work, and how to add one: see _Template.ps1 and the README.)

What it does:
  Setup  (stage 3, first boot)  installs the .NET Desktop Runtime that Dell Command
                                Update (DCU) needs, then DCU itself, then configures DCU.
  Update (stage 4, after sign-in) runs DCU for BIOS, firmware, drivers and Dell apps.

Things learned the hard way - do not "simplify" these away:
  - DCU will not apply updates until Windows setup has finished (exit code 3006),
    which is why Update runs in stage 4 and not in stage 3.
  - DCU's log file must be under C:\ProgramData\Dell; any other folder fails (exit code 107).
  - The DCU installer returns exit code 2 on success.
  - DCU 5.7.2 was the version tested. "/configure -silent -autoSuspendBitLocker=enable"
    and the /applyUpdates options below were checked against its "dcu-cli.exe /help".
#>

@{
    Name  = 'Dell'
    Match = 'Dell'                       # regex, tested against the computer's manufacturer

    # One short sentence for the USB builder's window: the tooltip of this vendor's checkbox.
    Description = 'Runs Dell Command Update during deployment: BIOS, firmware and Dell drivers.'

    # Boot drivers, way 1: OSDCloud's ready-made driver sets for the USB's boot environment (WinPE).
    # Valid names: Dell, HP, IntelNet, LenovoDock, Surface, USB, VMware, Nutanix
    # Empty for Dell on purpose: OSDCloud's "Dell" set looks the pack up on www.dell.com, which
    # refuses scripted requests. WinPEDriverPack below gets the same pack a way that works.
    WinPECloudDrivers = @()

    # Boot drivers, way 2: this vendor's own WinPE driver pack (.cab or .zip), downloaded by the builder.
    #   Find           returns the pack's download link. Here: Dell's driver pack catalog (a small file on
    #                  downloads.dell.com, the same server the packs are on) lists every pack; take the
    #                  newest one for WinPE 11.
    #   LastKnownGood  used when Find fails. Update it now and then from Dell's "WinPE 11 Driver Pack" page.
    #   Signer         the pack must be digitally signed by a publisher matching this (regex).
    WinPEDriverPack = @{
        Signer        = 'Dell'
        LastKnownGood = 'https://downloads.dell.com/FOLDER15124725M/1/WinPE11.0-Drivers-A11-KHF4P.cab'
        Find          = {
            param($Ctx)                                   # $Ctx.Temp = a scratch folder; Invoke-Download <url> <file> is available
            $cab = "$($Ctx.Temp)\DriverPackCatalog.cab"
            $xml = "$($Ctx.Temp)\DriverPackCatalog.xml"
            Invoke-Download 'https://downloads.dell.com/catalog/DriverPackCatalog.cab' $cab
            & "$env:windir\System32\expand.exe" $cab $xml | Out-Null
            $catalog = [xml](Get-Content $xml -Raw)
            $newest = $catalog.DriverPackManifest.DriverPackage |
                Where-Object { $_.type -eq 'WinPE' -and $_.path -match 'WinPE11\.0-Drivers-A\d+-\w+\.cab$' } |
                Sort-Object { [int]([regex]::Match($_.path, '-A(\d+)-').Groups[1].Value) } -Descending | Select-Object -First 1
            if (-not $newest) { throw 'no WinPE 11 pack in Dell''s driver pack catalog' }
            return "https://downloads.dell.com/$($newest.path.TrimStart('/'))"
        }
    }

    # Installers the USB builder downloads into OSDCloud\Config\Installers\Dell.
    #   Url        where to get it
    #   FileName   the name it is saved under
    #   Signer     the file must be digitally signed by a publisher matching this (regex)
    #   Sha256     optional: exact SHA256 fingerprint, for when a signature check is not enough
    #   MaxAgeDays optional: for "always latest" links, re-download when the saved copy is older
    Files = @(
        @{
            Name       = '.NET Desktop Runtime 10 (latest)'
            Url        = 'https://aka.ms/dotnet/10.0/windowsdesktop-runtime-win-x64.exe'
            FileName   = 'windowsdesktop-runtime-10-win-x64.exe'
            Signer     = 'Microsoft'
            MaxAgeDays = 14
        }
        @{
            # To move to a newer DCU: replace Url and FileName (Dell's driver page
            # for "Dell Command | Update Windows Universal Application" has the link),
            # then re-test one deployment and check "dcu-cli.exe /help" still lists the options used below.
            Name     = 'Dell Command Update 5.7.2'
            Url      = 'https://dl.dell.com/FOLDER15013620M/1/Dell-Command-Update-Windows-Universal-Application_M9H5F_WIN64_5.7.2_A00.EXE'
            FileName = 'Dell-Command-Update-Windows-Universal-Application_M9H5F_WIN64_5.7.2_A00.EXE'
            Signer   = 'Dell'
        }
    )

    # ---- Stage 3: install the update tool -----------------------------------------
    Setup = {
        param($Ctx)
        if (-not ($Ctx.Installers -and (Test-Path $Ctx.Installers))) { Write-Warning "Dell installers folder not found ($($Ctx.Installers))"; return }

        $net = Get-ChildItem $Ctx.Installers -Filter 'windowsdesktop-runtime-*.exe' | Sort-Object Name -Descending | Select-Object -First 1
        if (-not $net) { Write-Warning '.NET Desktop Runtime installer not found; skipping Dell Command Update'; return }
        $rc = Invoke-Install ".NET Desktop Runtime ($($net.Name))" $net.FullName "/install /quiet /norestart /log `"$($Ctx.Logs)\dotnet_install.log`"" 10
        if (@(0, 3010, 1641) -notcontains $rc) { Write-Warning 'The .NET Desktop Runtime did not install; skipping Dell Command Update'; return }

        $dcu = Get-ChildItem $Ctx.Installers -Filter 'Dell-Command-Update*.exe' | Sort-Object Name -Descending | Select-Object -First 1
        if (-not $dcu) { Write-Warning 'Dell Command Update installer not found'; return }
        $null = Invoke-Install 'Dell Command Update (exit code 2 = success)' $dcu.FullName '/s' 15

        $cli = @("$env:ProgramFiles\Dell\CommandUpdate\dcu-cli.exe", "${env:ProgramFiles(x86)}\Dell\CommandUpdate\dcu-cli.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
        if (-not $cli) { Write-Warning 'dcu-cli.exe not found after the install'; return }
        Start-Sleep -Seconds 20                                   # give the DCU service time to start
        $null = Invoke-Install 'DCU configure' $cli '/configure -silent -autoSuspendBitLocker=enable' 5
    }

    # ---- Stage 4: apply updates. Must answer 'Done', 'Reboot', 'Retry' or 'Failed' -
    Update = {
        param($Ctx)
        $IncludeBios = $true                                      # $false = never flash the BIOS during deployment

        $cli = @("$env:ProgramFiles\Dell\CommandUpdate\dcu-cli.exe", "${env:ProgramFiles(x86)}\Dell\CommandUpdate\dcu-cli.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
        if (-not $cli) { Write-Warning 'Dell Command Update is not installed (see 2-FirstBoot.log); no Dell updates were applied'; return 'Failed' }

        $types = 'firmware,driver,application'
        if ($IncludeBios) {
            # Never flash a BIOS on battery power.
            $battery = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue
            $onBattery = $battery -and ($battery.BatteryStatus -in 1, 4, 5)
            if ($onBattery) { Write-Warning 'On battery power; BIOS update left out of this pass' } else { $types = "bios,$types" }
        }

        New-Item -ItemType Directory -Force -Path 'C:\ProgramData\Dell' | Out-Null
        $log  = "C:\ProgramData\Dell\DCU_apply_pass$($Ctx.Pass).log"
        $dcuArgs = "/applyUpdates -silent -reboot=disable -updateType=$types -autoSuspendBitLocker=enable -outputLog=$log"

        # 3006 = Windows setup still finishing, 6 = DCU already busy: wait a minute and ask again (up to 20 min).
        $deadline = (Get-Date).AddMinutes(20)
        while ($true) {
            $rc = Invoke-Install "DCU apply ($types)" $cli $dcuArgs 45
            if (($rc -ne 3006) -and ($rc -ne 6)) { break }
            if ((Get-Date) -gt $deadline) { Write-Warning "DCU still blocked (code $rc) after 20 minutes"; break }
            Write-Warning "DCU is blocked (code $rc); asking again in 60 seconds"
            Start-Sleep -Seconds 60
        }
        Copy-Item $log "$($Ctx.Logs)\DCU_apply_pass$($Ctx.Pass).log" -Force -ErrorAction SilentlyContinue

        # DCU exit codes: 0 = updates applied, no restart needed; 500 = nothing to apply;
        #                 1 = restart required; 5 = a restart from an earlier step is still pending.
        if ($rc -eq 0 -or $rc -eq 500) { return 'Done' }
        if ($rc -eq 1 -or $rc -eq 5)   { return 'Reboot' }
        Write-Warning "DCU returned $rc (see $log)"
        return 'Retry'
    }
}
