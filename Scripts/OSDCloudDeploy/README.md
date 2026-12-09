# RANDYS OSDCloud deployment USB

Boot a new computer from this USB and it installs Windows 11, names the computer, sets up the local
Administrator, installs Windows and manufacturer updates (drivers, firmware, BIOS), and stops at the
Administrator desktop. Apps (the Automate agent included) and domain join come afterwards, with the
Apps Deploy menu the deployment leaves on the desktop.

It is built on [OSDCloud](https://github.com/OSDeploy/OSD), which downloads Windows and drivers
from Microsoft and the manufacturer at deployment time, so there is no image to maintain.

## Build a USB

You need: a Windows 10/11 PC, an administrator account, internet, and a USB drive of 16 GB or more
(32 GB+ recommended; it also caches Windows images).

1. Run **`Build-OSDCloudUSB.bat`** and approve the elevation prompt. A window opens.
2. **Which USB drive?** Pick the drive. *Update it* keeps the Windows images already cached on a
   deployment USB; *Erase it and build from scratch* is for a new drive.
3. **What goes on it?** (In the window, hover over any option for a short explanation.)

   | Option | Ticked (default) | Unticked |
   |---|---|---|
   | Dell update tool (one box per brand) | Dell Command Update runs during deployment: BIOS, firmware, Dell drivers. | Faster deployment; drivers from Windows Update only. |
   | Apps Deploy menu | `AppsDeploy.bat` appears on the Administrator's desktop when the deployment finishes, and sits in the USB's `Application Deployment` folder for running on any computer. It downloads the current menu from GitHub each time it runs. | Not placed; add it by hand if needed. |
   | Wi-Fi in the boot environment | *Off by default, not yet proven.* Downloads Intel's current Wi-Fi driver and builds the boot image from this PC's Windows Recovery image. | Wired Ethernet only (the tested way). |

4. **This PC**: *eject when finished* is on by default; tick *fresh boot environment* to pick up a newer OSDCloud, or *remove the saved build
   files* when you are done building USBs.
5. Click **Erase and build** / **Update USB** and wait. The first build on a PC takes 20-40 minutes
   (Windows ADK + boot environment); after that a USB takes about 5 minutes.
6. Pull the USB out: it is ejected automatically when the build finishes (untick *Eject the USB when it is
   finished* to keep it connected).

**Style.** The dropdown at the bottom-left switches the look: RANDYS (the company style, default), RANDYS Dark, or
Frutiger Aero (the original blue). The choice is remembered on that PC; a PC that has never chosen follows
the Apps Deploy menu's choice.

**How old is a USB?** Three places show when it was last built or updated: the file
`USB last updated <date>.txt` at the top of the USB (it also lists what is on it), the drive list in
the builder window, and the bottom of the deployment dialog. After 30 days (`UpdateAfterDays` in the
worker's settings) the last two flag it as due. Updating refreshes the scripts, Dell Command Update,
.NET, the Apps Deploy launcher and the boot files.

`Build-OSDCloudUSB.bat` always downloads the current builder from GitHub, so that one file is all a
tech needs. `Build-OSDCloudUSB-Test.bat` runs the copy in its own folder instead (for testing changes).

Without the window (scripting, or if the window misbehaves), from an administrator PowerShell:
`.\Build-OSDCloudUSB.ps1 -DiskNumber 1 -Mode Wipe` (add `-NoAppsDeploy`, `-SkipVendor Dell`, `-WiFi`,
`-Eject`, `-RebuildWinPE`, `-Cleanup` as needed; `Get-Disk` shows the number).

## Deploy a computer

1. Plug in **wired Ethernet** and power. Boot from the USB (Dell: **F12**).
   (A USB built with the Wi-Fi option asks for a Wi-Fi network when it finds no wired one. Use **RANDYS_Guest**:
   RANDYS_Team needs a web sign-in, which the boot environment cannot do. The computer stays on that Wi-Fi afterwards.)
2. In the OSDCloud window, check the Windows version/edition and click **Start**.
3. Fill in the RANDYS dialog: computer name, Administrator password (twice), site.
4. Confirm the disk wipe. From here on, leave it alone.
5. The USB can be unplugged once Windows starts for the first time (leave it in the first time you try a new build).

It restarts about five times and takes roughly 50 minutes. It is finished when
**`RANDYS deployment finished.txt`** appears on the Administrator's desktop, together with **`AppsDeploy.bat`** for installing apps.
Do not power it off while the screen is black after a restart notice: that can be a BIOS update.

## How it works

| Stage | When | Script (on the USB under `OSDCloud\Config\Scripts`) | What it does |
|---|---|---|---|
| 1 | WinPE, after **Start** | `Startup\Get-RPSDeployInfo.ps1` | Shows the dialog; keeps the answers in memory |
| 2 | WinPE, after Windows is applied | `Shutdown\Set-RPSUnattend.ps1` | Writes the answer file (name, time zone, Administrator, skip first-run screens); copies installers to C:; saves the Wi-Fi connection if one is in use |
| 3 | First boot, as SYSTEM, nobody signed in | `SetupComplete\Install-RPSBaseline.ps1` | Reconnects Wi-Fi (Wi-Fi deployments), vendor update tool, Windows Update, registers the stage 4 task |
| 4 | After each sign-in, until finished | `SetupComplete\Install-RPSPostLogon.ps1` | Vendor updates with restarts; then puts the Apps Deploy menu on the desktop and removes auto sign-in, the stored password and the temporary files |

Between stages OSDCloud itself applies Windows, the driver pack and its own Windows Update steps
(switched on by `OSDCloud\Automate\Start-OSDCloudGUI.json`).

Everything the deployment leaves behind is in **`C:\ProgramData\RWW\OSDCloud`**. Logs are in its
`Logs` folder, one per stage: `1-WinPE.log`, `2-FirstBoot.log`, `3-PostLogon.log`, plus installer logs.

## The files

| File | What it is |
|---|---|
| `Build-OSDCloudUSB.bat` / `-Test.bat` | Launchers: elevate, fetch from GitHub (or not), open the window |
| `Build-OSDCloudUSB-UI.ps1` | The window. Collects choices, starts the worker hidden, shows its output |
| `Build-OSDCloudUSB.ps1` | The worker: all the real work, no questions. Its `$Settings` block and `param()` list are the two places to look first |
| `Payload\` | Copied to the USB as it is: the four deployment stages and the vendor modules |

## Changing things

| To change | Edit |
|---|---|
| Sites / time zones in the deployment dialog | the `$Sites` table at the top of `Startup\Get-RPSDeployInfo.ps1` |
| Which OSDCloud options are pre-ticked | `Payload\Automate\Start-OSDCloudGUI.json` |
| Dell Command Update version, or turn BIOS updates off | `SetupComplete\Vendors\Dell.ps1` |
| Where the Apps Deploy launcher comes from, ADK links, boot drivers, Intel's Wi-Fi page | the `$Settings` block at the top of `Build-OSDCloudUSB.ps1` |
| How many update attempts before giving up | `$MaxPasses` in `SetupComplete\Install-RPSPostLogon.ps1` |
| The window's colours and fonts | the `$Themes` tables at the top of `Build-OSDCloudUSB-UI.ps1` (RANDYS, RANDYS Dark, Frutiger Aero - the same three as the Apps Deploy menu; keep the two files in step) |
| Add an option to the window | a control in the main window's XAML and a line in `$getChoices` (`-UI.ps1`), plus a parameter in the worker's `param()` |

After a change, run the builder and choose **Update it** on each USB. Rules worth knowing:

- OSDCloud runs **every** `.ps1` under `Startup` and `Shutdown`. Keep exactly one script in each.
- Never put scripts in `C:\OSDCloud\Config` on the build PC: they get baked into the boot image and run twice.
- Every installer must go through `Invoke-Install` (it has a timeout). A plain `Start-Process -Wait`
  once hung a deployment for hours.
- The worker must never ask a question (`Read-Host`): it runs hidden, so nobody could answer.
- The Intel Wi-Fi driver has no version number to maintain: the worker reads the current download
  link and fingerprint from Intel's page each time, and only accepts drivers with valid signatures.
  If Intel redesigns the page, `Find-IntelWiFiLink` in the worker is the one function to fix.

## Adding a brand (Lenovo, HP, ...)

A computer of any brand already deploys: OSDCloud picks the manufacturer's driver pack and Windows
Update adds the rest. A vendor module only adds that manufacturer's own update tool.

1. Copy `SetupComplete\Vendors\_Template.ps1` to `Lenovo.ps1` in the same folder.
2. Fill in its five parts: name, manufacturer match, boot drivers (an OSDCloud driver set and/or the
   vendor's own WinPE driver pack), files to download, and the
   `Setup` / `Update` steps. `Dell.ps1` is the worked example.
3. Run the builder: a "Lenovo update tool" checkbox is there by itself. Choose **Update it**, then test one deployment on that brand.

Nothing else needs editing: the window, the worker and both deployment stages find the new file by themselves.

## When something goes wrong

| Symptom | Look at |
|---|---|
| Builder stops | The red lines in the progress window; **Open log file** shows everything (`C:\ProgramData\RWW\OSDCloudUSB\Logs`). Building again is safe. |
| Window does not open | The console behind it shows the error. The worker can be run by hand (see *Build a USB*). |
| Intel Wi-Fi driver cannot be downloaded | Download Intel's "Wi-Fi drivers for IT administrators" zip in a browser and extract it into `C:\ProgramData\RWW\OSDCloudUSB\WinPEDrivers` |
| "The Wi-Fi template could not be built" | The build PC's Windows Recovery Environment is off: `reagentc /info`, then `reagentc /enable` |
| "Signature" error on a download | The file is not signed by the publisher the vendor module expects. Check the URL in `Vendors\*.ps1`. |
| Boot drivers could not be downloaded | The message names the link. Download that file in a browser, save it as it is into `C:\ProgramData\RWW\OSDCloudUSB\WinPEDrivers` and build again: the builder unpacks it. (Dell's pack comes from `WinPEDriverPack` in `Vendors\Dell.ps1`.) |
| Builder cannot build WinPE | Security software blocking DISM on the build PC; ask for a temporary exclusion on `C:\OSDCloud`. |
| WinPE shows no disk or no network | Boot drivers: `WinPECloudDrivers` in the vendor module, or add drivers to `C:\ProgramData\RWW\OSDCloudUSB\WinPEDrivers`, then tick *fresh boot environment* |
| Stuck on "Just a moment..." for 30+ min | Stage 3. Boot the USB again, do not deploy, and read `C:\ProgramData\RWW\OSDCloud\Logs\2-FirstBoot.log` |
| Dell updates missing | `3-PostLogon.log` and `DCU_apply_pass*.log`. DCU exit codes: 500 none left, 1 restart needed, 3006 Windows setup not finished |
| Still signs in automatically | Stage 4 did not finish. Sign in once more and wait, or read `3-PostLogon.log` |

## Security

- The Administrator password is typed at deployment and is stored on the new computer (answer file
  and auto sign-in) until stage 4 removes it. **Finish or wipe any machine that stalls.**
- The USB holds no passwords or company credentials. (USBs built before v2.7 carried the Automate agent,
  whose `.mst` contains the Automate server password: choose **Update it** on those to remove it.)
- On a Wi-Fi deployment the Wi-Fi password is saved in plain text on the new computer from stage 2 until stage 3
  has reconnected (minutes); after that only Windows' own protected copy remains.
- Downloaded installers and drivers must carry a valid signature from the expected publisher or the build stops.
- The window confirms before erasing, and the worker refuses any disk that is not a plain USB drive or is not the exact drive that was picked.

## Not yet proven

- A real BIOS flash: the test OptiPlex was already current, so that step has only ever reported "nothing to do".
- Any brand other than Dell (the Lenovo lines in `_Template.ps1` are a starting point, not tested).
- The builder window (v2.0) and the Wi-Fi option: written and syntax-checked, not yet run on a real PC.
- Wi-Fi-only deployment, even with the Wi-Fi option. Use wired Ethernet until one has been tested.
- Unplugging the USB early: stage 2 now copies the installers to C:, and stage 3 falls back to the USB if that copy is missing.
