<#
TEMPLATE for a new vendor module. Files starting with "_" are ignored, so this one never runs.

To add a brand (example: Lenovo):
  1. Copy this file to Lenovo.ps1 in this same folder.
  2. Fill in the five parts below.
  3. Run the USB builder again and choose "Update it" - a "Lenovo update tool" checkbox appears by itself; it downloads the Files listed here
     and rebuilds the boot environment if its boot drivers changed.
  4. Test one deployment on that brand and read
     C:\ProgramData\RWW\OSDCloud\Logs\2-FirstBoot.log and 3-PostLogon.log.

A brand WITHOUT a module still deploys fine: OSDCloud picks the manufacturer's driver
pack by itself and Windows Update adds the rest. A module only adds the vendor's own
update tool (BIOS, firmware, vendor drivers).

Functions you can use (from RPS-Common.ps1):
  Invoke-Install <label> <exe> <arguments> <timeout minutes>   -> exit code (-1 = timed out)
  Write-Step <text>                                            -> timestamped log line
$Ctx gives you:
  $Ctx.Installers   folder holding this vendor's Files   (OSDCloud\Config\Installers\<Name>)
  $Ctx.Logs         C:\ProgramData\RWW\OSDCloud\Logs
  $Ctx.Pass         1, 2, 3...  (Update only)
#>

@{
    # 1. Name: also the name of the installers subfolder.
    Name  = 'Lenovo'

    # 2. Match: regex tested against the manufacturer Windows reports.
    #    Check a machine with:  (Get-CimInstance Win32_ComputerSystem).Manufacturer
    Match = 'Lenovo'

    #    Description: one short sentence, the tooltip of this vendor's checkbox in the USB builder's window.
    Description = 'Runs Lenovo System Update during deployment: BIOS, firmware and Lenovo drivers.'

    # 3. Driver sets added to the USB's boot environment so it can see this hardware's
    #    disk and network. Valid names: Dell, HP, IntelNet, LenovoDock, Surface, USB, VMware, Nutanix
    #    (There is no "Lenovo" set; IntelNet covers most Lenovo wired network cards.)
    WinPECloudDrivers = @('IntelNet')
    #    Optional, instead of or as well as the line above: the vendor's own WinPE driver pack.
    #    The builder downloads it, checks its signature and adds it to the boot environment.
    #    See Dell.ps1 for a Find that reads the newest link from the vendor's catalog.
    # WinPEDriverPack = @{
    #     Signer        = 'Lenovo'
    #     LastKnownGood = 'https://download.lenovo.com/.../winpe-pack.zip'   # a .cab or .zip
    #     Find          = { param($Ctx) return $null }                        # $null = use LastKnownGood
    # }

    # 4. Files the USB builder downloads. Signer is required; Sha256 pins an exact version.
    Files = @(
        # @{
        #     Name     = 'Lenovo System Update'
        #     Url      = 'https://download.lenovo.com/...'         # from Lenovo's support site
        #     FileName = 'system_update_x.x.x.exe'
        #     Signer   = 'Lenovo'
        #     Sha256   = ''
        # }
    )

    # 5a. Setup: stage 3, first boot, as SYSTEM, nobody signed in. Install the update tool here.
    Setup = {
        param($Ctx)
        # NOT TESTED - example only:
        # $exe = Get-ChildItem $Ctx.Installers -Filter 'system_update*.exe' | Select-Object -First 1
        # if ($exe) { $null = Invoke-Install 'Lenovo System Update' $exe.FullName '/VERYSILENT /NORESTART' 10 }
    }

    # 5b. Update: stage 4, after sign-in. Runs again after each restart it asks for.
    #     MUST end by returning one of:
    #       'Done'    nothing left to do          'Reboot'  restart, then run me again
    #       'Retry'   try again in a few minutes  'Failed'  cannot work here, stop trying
    #     Remove this whole entry if the vendor has no update step.
    Update = {
        param($Ctx)
        # NOT TESTED - a starting point taken from Lenovo's System Update deployment guide:
        # $tvsu = "${env:ProgramFiles(x86)}\Lenovo\System Update\tvsu.exe"
        # if (-not (Test-Path $tvsu)) { return 'Failed' }
        # $rc = Invoke-Install 'Lenovo System Update' $tvsu '/CM -search A -action INSTALL -includerebootpackages 1,3,4 -noicon -noreboot -nolicense' 45
        # Work out from the tool's exit code / log whether a restart is needed, then:
        # return 'Reboot'
        return 'Done'
    }
}
