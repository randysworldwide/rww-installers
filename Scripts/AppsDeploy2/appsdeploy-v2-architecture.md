# AppsDeploy v2 — How It Works and Why

AppsDeploy is RANDYS's tool for installing, uninstalling, updating, and repairing workstation software. A tech checks boxes for the apps a machine should have, clicks Proceed, and the tool makes the machine match. It works on a bench machine before shipping, in a user's live session, or remotely as SYSTEM through Automate Backstage.

It replaced the v1 Apps-Deploy-Menu as part of the deployment overhaul: OSDCloud now handles imaging and baseline agents, Intune handles user-driven apps, and AppsDeploy covers everything a tech applies by hand.

## Running it

Run `AppsDeploy.bat` from `rww-installers/Scripts/AppsDeploy2/`. It elevates itself, downloads the latest scripts from GitHub into `%TEMP%`, and launches. The bat works standalone (e.g. from the Automate Shared Toolbox), and because it always pulls from GitHub, updating the repo updates every machine. If GitHub is unreachable it runs the last downloaded copy and says so.

Techs are expected to run it one of two ways: **through Backstage** (runs as SYSTEM, text menu) or **signed in to the machine as the local `.\administrator` account** (full window). Everything is installed **machine-wide** — for every user of the machine, not just the account that ran the tool.

Logs: `C:\ProgramData\RWW\AppsDeploy\Logs\` — one log plus the job plan per run.

## The pieces

- **AppsDeploy.bat** — launcher: elevate, download, run.
- **AppsDeploy-UI.ps1** — the menu and progress window. Never installs anything itself.
- **AppsDeploy-Worker.ps1** — a separate process that does the actual work.
- **AppsDeploy-Manifest.ps1** — the app catalog: how to detect, install, and uninstall each app, how to read its version, plus the role profiles. **To add an app or a role profile, edit only this file** — a new entry automatically gets the wrench, the Update button (if winget-installed), version display, detection, cancel cleanup, share gating, and console mode.

## The four design rules

**1. The UI and the worker are separate processes.** In v1, installs ran inside the GUI process and heavy installers froze the window. In v2 the UI writes a job file, launches the worker, and just tails its log. They share nothing else, so the GUI cannot freeze no matter what an installer does.

**2. Detection is the truth, not exit codes.** Installers lie — Logi Options+ returns an "error" code on success, and ZAC's v1 "chronic failures" were actually successes. So every app has a detection check (is it really installed?). The worker detects before each step (skip if already done) and after (that result, not the exit code, decides pass/fail). The menu checkboxes always show what's actually on the machine. One deliberate exception: an **Update** step also requires a sane winget exit code, because detection can only see "still installed," which is true whether or not an update happened — a broken winget once produced an all-green update run that updated nothing.

**3. One install method per app, no automatic fallbacks.** An early build tried a second method when the first failed. That made failures ambiguous and the code hard to trust, so it was removed: each app has exactly one silent install method and one uninstall method, which works or fails clearly in the log. If an app keeps failing silently, the tech lights its **wrench** (below) to get the vendor's normal wizard — the only fallback, and a visible per-app human choice.

**4. Cancel cleans up after itself.** Cancel kills the worker and then sweeps the one app that was mid-flight: a cancelled install gets uninstalled, a cancelled update or repair gets a repair reinstall. (Office is special — see below.)

### When another installation is already running

Windows runs only one installer at a time. If something else is installing when a step starts (Windows Update, an Automate-pushed install, an installer left waiting on a prompt), the step fails with **code 1618**, "another installation is already in progress". Instead of failing the step, the tool asks **"Try <app> again?"** in the bar at the bottom of the progress window, with a 10-minute countdown:

- **Yes** — try the step again now (press it once the other install is done). If it is still busy, the question comes back.
- **No** — the step is marked failed and the run moves on.
- **No answer in 10 minutes** — it tries again once by itself; if Windows is still busy then, the step fails.

The log names the other installer when Windows shows one, and adds a line when Windows Installer reports it is free again. In Backstage's text menu the same question is answered with the Y or N key. This is a retry of the same install method, not a fallback to a different one.

## The row buttons: Update and the wrench

Each row can carry two toggles at its right edge. Both are per app, so one Proceed can mix silent installs, an update, and a repair.

**Update** (the word, next to the wrench) appears on apps that are installed, staying installed, and update-managed by this tool — meaning winget-installed, or carrying an explicit `Update` spec in the manifest (Windows App and Windows Terminal). Lit, it queues an update of that one app. It replaced an earlier "update all installed apps" button: updating is chosen app by app. Apps that update themselves (Chrome, Claude, Office) have no Update button.

**Choosing the version.** An update goes to the **newest** version by default — including across major versions (Node 24 → 26). When Update is lit, a dropdown appears beside it: `Latest (x)` is preselected, and below it every other published version newer than what is installed, newest first. Picking one makes the update stop at exactly that version; the row then reads "(will be UPDATED to 24.22.3)". When the latest is the only newer version, the dropdown has just that one entry. The list is fetched from winget (`winget show --versions`) in the background the first time Update is lit, so unlike the latest-version display it needs a working winget client; if it can't be loaded, only Latest is offered and the dropdown's tooltip says why. Only newer versions are offered — this is not a downgrade tool.

**The wrench** is shown whenever the app is installed or checked to be installed. Lit (green), it means **"show the vendor's own installer window for this app instead of running silently"**, and what that does follows from the row's state:

- Checked but not installed → an **interactive install** (the vendor's setup wizard).
- Unchecked but installed → an **interactive uninstall**.
- Update lit as well → an **interactive update**.
- Installed, staying installed, nothing else queued → a **Repair**: the installer runs again over the existing install, and the vendor's setup opens with its own Repair/Modify options.

Repairs are verified by detection like everything else, and a repair of a share-based app needs the share just like its install does. In Backstage's console mode the same things exist as `U <num>` (update — it lists the versions and Enter takes the latest) and `E <num>` (repair), always silent — a vendor window on a hidden desktop would be invisible and hang the run.

### How an update actually runs

For winget apps: `winget upgrade --id <package>` (plus `--version <v>` when the tech picked one). Two things were learned the hard way:

- **winget can only upgrade what it can match to the package id, and that matching is unreliable.** Several ids can share one installer: Node.js is published as `OpenJS.NodeJS.LTS` *and* per major (`OpenJS.NodeJS.24`), and winget files an installed copy under the versioned id — so `upgrade --id OpenJS.NodeJS.LTS` answers "No installed package found" for a Node that is plainly there. When an update gets that answer, the worker runs `winget install` of the same package over the top instead (the tool's own detection already proved the app is installed). Same engine, same package, different verb. Confirmed on a real machine: Node 24.14.0 → 26.13.1 this way.
- **A version can live under a different id than the app's usual one.** Node 24.22.3 exists only under `OpenJS.NodeJS.24`. A manifest entry can list extra ids in `VersionSources`; the dropdown merges their versions, and a chosen version carries its id to the worker. Node's uninstall goes through its MSI registration for the same reason — `winget uninstall --id OpenJS.NodeJS.LTS` would not find it.

- **winget can say "no available upgrade" when one exists.** Seen with Acrobat Reader and Node.js: the menu showed a newer version (read straight from winget's published index), but the winget client on the machine answered that nothing newer was available, even right after a clean `winget source update`. The account's index package was two days old and `winget source update` reported "Done" without replacing it; why is not established. The worker logs the version of the account's index package (`Microsoft.Winget.Source`, numbered by build date), refreshes the sources and asks again. If winget still says no, the worker fetches that version's manifest files from the public winget catalog on GitHub and runs `winget install --manifest` on them, so winget installs the exact version without consulting its index; it still does the download, hash check and silent install. This needs winget's `LocalManifestFiles` admin setting, which the worker turns on for that one command and turns back off if it was off before. Windows treats an installer downloaded this way as "from the Internet" and stopped .exe installers (VS Code, Acrobat Reader) behind an "Open File - Security Warning" Run/Cancel box, so the worker sets `SEE_MASK_NOZONECHECKS=1` for that one command to skip the prompt; winget has already checked the installer against the catalog's hash.

**An update that changes nothing is a failure.** The menu passes along the version it expects the update to reach (the newest, or the one picked). If the app is still at its old version afterwards and below that, the step fails with "still at X -- version Y is available but was not applied".

Windows App and Windows Terminal update through the machine-wide path described under "Store-style apps" below, not through the winget client.

Every update logs the installed version before and after ("Version changed: 24.14.0 -> 26.13.1"), so the log states what happened rather than leaving it to winget's output.

## Versions on every row

Each row shows what is installed and what is newest, so a tech can judge at a glance: `(installed 24.08)  → 25.01 available` in amber, `(up to date)`, or `(latest 25.01)` when the app isn't installed. A newer version also bolds that row's Update button, and the confirmation dialog lists updates as `7-Zip (24.08 → 25.01)`.

- **Installed version** is read locally at scan time — Add/Remove Programs registry data or the Appx package (installed for a user, or provisioned for the machine) — so it shows in every session type. Each manifest entry declares where to look in a `VersionOf` field (an ARP name pattern, exact product codes, Appx package names, or a small script).
- **Latest version** is read from winget's own published index file, directly: `cdn.winget.microsoft.com/cache/source2.msix` is a ZIP holding a SQLite database with a `packages` table (`id`, `latest_version`). The menu downloads it on a background thread, caches it in `C:\ProgramData\RWW\AppsDeploy\Cache` for four hours, and queries it with Windows' built-in `winsqlite3.dll`. **This does not need the winget client to work**, so versions show even in a session where winget itself is failing or as SYSTEM. Confirmed working against the live index. The package id looked up defaults to the app's winget install id; a `LatestId` field sets it for apps installed another way (Chrome, Windows App, VC++) or opts out.
- The footer of the menu reports the lookup ("Latest versions checked 11:14 AM"), or says it is unavailable with the reason on hover. Seeing the latest version does not mean the update can run from that session — a winget app's Update still goes through the winget client.
- The comparison is deliberately loose (first dotted-number run on each side); when the two strings can't be compared the row just shows both without a verdict.
- Self-updating apps (Chrome) still show "available" with no Update button — information only.

## Install methods (engines)

Each manifest entry names one engine for install and one for uninstall (a repair re-runs the install engine over the top — the standard repair for MSI-based installers; winget gets `--force`):

| Engine | What it does |
|---|---|
| Winget | Installs from winget with `--scope machine`. Three entries omit that switch (.NET Desktop Runtime, Logi Options+, Dell Command Update) only because their installers reject it — they are machine-wide installers anyway. |
| Msi | Downloads an MSI from a URL and installs silently. |
| MsiRegistry | Uninstalls via `msiexec /x` using the app's registry entry (by name or exact ProductCode). |
| Registry | Uninstalls non-MSI apps via their own registered uninstaller with the right silent switches. |
| Odt | Microsoft Office, via the Office Deployment Tool. |
| Custom | A script in the manifest, for anything the above can't express. It receives the action (Install/Update/Repair), interactivity, any variant choice, and any chosen version. |

**Key pattern:** winget *installs* are reliable, but its "silent" *uninstalls* often pop the vendor's full wizard (VLC, VS Code, Firefox). Those apps install with Winget and uninstall with Registry.

### Store-style apps (Windows App, Windows Terminal, Claude) — installed for every user

These ship as MSIX packages, which Windows installs **per user**. A plain `winget install` would give the app only to the account running the tool — useless when that account is `.\administrator` or SYSTEM. So the tool **provisions** them instead (`Add-AppxProvisionedPackage`): the package is staged on the machine and Windows registers it for each user at their next sign-in.

For Windows App and Windows Terminal the installer is found without the winget client:

1. Read the package's entry in Microsoft's public winget catalog on GitHub (`microsoft/winget-pkgs`) — it gives the installer URL, its SHA-256, and the frameworks the app depends on.
2. Download the installer and verify the SHA-256. A mismatch fails the step.
3. For each dependency (VCLibs, Windows App Runtime, UI.Xaml): skip it if the machine already has a new enough version, otherwise fetch it the same way.
4. Provision the package for all users.

GitHub limits anonymous reads and has answered "429 Too Many Requests" to a single request from the office. A refused read is retried through GitHub's API address and then once more after a wait, and each catalog file is kept in `C:\ProgramData\RWW\AppsDeploy\Cache\Catalog` after its first successful read. If GitHub keeps refusing, the step fails and says so.

Because none of this touches the winget client, it works as SYSTEM and is immune to the winget account problem below. Update uses the same path (and skips when the machine is already current); the version dropdown works for these two as well. Claude is provisioned from Anthropic's own evergreen MSIX URL and updates itself.

Uninstall removes the package for all users and de-provisions it.

### winget under an account that has never signed in

This does not arise in the two expected ways of running the tool. It arises when a tech **elevates with a different admin account from inside someone else's session** — and it cost an afternoon to pin down on one machine (WSWA1ITG070), so it is recorded here.

**What was observed**

- Every winget call as the elevating admin account returned `0x8A15000F` ("data required by the source is missing"). Source reset, cache purge, client update and package reset all failed to fix it. The network was fine.
- The AppxDeploymentServer log showed why: winget's source data is a per-user MSIX package (`Microsoft.Winget.Source`), and Windows refused to register it for the admin account with error 0x80073D19, "an error occurred because a user was logged off".
- After the admin account **signed in to the machine once**, winget worked for it. A week later it still worked from an elevated prompt with that account *not* signed in, after a reboot, and the source package had refreshed to that day's index.

**What that supports**

The fix is one interactive sign-in as that account on that machine (Switch User is enough). The account does not need to be signed in while the tool runs.

**What is not established**

Whether the sign-in was the whole cause. The same week also included registering a newer App Installer for that account and resetting the package, so those can't be ruled out. This has been seen on one machine only. If winget fails for an account that *has* signed in to the machine before, treat it as a new problem.

**What the tool does**

On a winget source error, the worker compares the running account to the signed-in user. If they differ, it logs one message recommending the one-time sign-in and skips winget for the rest of the run, since the repair ladder below did not help in this case. **Everything that isn't winget is unaffected** — MSI, Office, Registry uninstalls, the share-based installs (CW agent, Cisco, MXAdmin), and the store-style apps above.

### winget self-heal ladder

The first winget step of every run logs the client version. When winget fails with a source error on the signed-in user's own account, the Winget engine climbs an escalation ladder on its own, each rung fixing a real failure class:

1. `winget source update` + retry (stale source cache).
2. `winget source reset --force` + retry (broken source list).
3. Purge the cached source data — the `Microsoft.Winget.Source` package and App Installer's data folders — + retry (a reset rewrites the list, not the data; the purge logs exactly what it could and couldn't delete).
4. Update the winget client itself + retry. Cheapest first: a newer App Installer already **staged** on the machine but not registered for this user gets registered (one command, no download — profiles can carry different versions). Otherwise it checks **both** GitHub's latest release and `aka.ms/getwinget` — not in sync, GitHub often runs ahead — and skips the ~200 MB download when nothing newer is served.
5. Reset the App Installer package (same as Settings > Apps > App Installer > Reset) + retry (its data folders persist across client reinstalls).

Only after all five fail is winget declared dead for the rest of the run: later winget steps fail fast with one clear line each, and the tool fetches the source index **directly from `cdn.winget.microsoft.com`** and reports the verdict — a real package (PK signature) means the problem is machine-local; HTML/garbage or a blocked fetch means a web filter or SSL inspection is the root cause. For anything deeper: `winget source update --verbose-logs` (log lands in `...\LocalState\DiagOutputDir`) and the AppxDeploymentServer/Operational event log say exactly what failed.

## Office

Office products install via the ODT `setup.exe` from the software share, with a minimal config generated on the fly (one product, en-US). Each product (M365 Apps, Office 2021, Project, Visio, standalone Outlook) is its own menu entry. Installs are slow and silent, so the log reports Click-to-Run's disk usage every 30 seconds and warns if it stalls.

Two things to know:
- **Uninstalls never need the share** — setup.exe is cached locally at install time.
- **Cancelling Office:** the Click-to-Run *service* keeps installing after setup.exe dies, so the cancel sweep stops the service first. And if a C2R install is ever force-killed outside the tool, a leftover process can hang the *next* Office install at 0% CPU — reboot to clear it.

## The network share

Apps installed from `\\svazdfs001\systems$` are tagged "(uses network share)" in the menu. The tool only asks for credentials when the selected plan actually needs the share, tries silent access first, and pre-fills `RPSINC\` in the prompt — expect the prompt when running as `.\administrator` or SYSTEM, since neither has domain access of its own. The connection is temporary and credentials are never saved. A plan with no share-based apps never sees any of this.

## Menu features

- **Categories** in deployment order (Runtimes → Agents → Office → Communications → Browsers → Utilities → Development), alphabetical within.
- **Profiles** — "Standard" and "Developer" pre-check a known-good app set on top of whatever's installed. Profiles never uncheck or uninstall anything. Lists live in the manifest; a new role for deployment = a new profile there (a name plus a list of app names).
- **Rescan** — re-detect everything (and re-read versions) on demand.
- **Per-row Update button with version dropdown, wrench, and versions** — see the sections above.
- **Site dropdown** on the ConnectWise agent row (inboard of the buttons) — picks which client site the agent binds to. Proceeding with the default "New PCs" still selected asks for confirmation, because installing an agent under the wrong site is an easy mistake. The choice also rides a repair.
- **Restart needed** — when an installer says the PC must be restarted to finish (seen with an Acrobat Reader update), the step's result line says so, the run ends with a "RESTART NEEDED" line naming the apps, and the progress window's header repeats it. The step still counts as succeeded.
- **Liveness** — a status dot, an elapsed/last-output ticker, and streamed installer output, so a quiet log never leaves you guessing whether it's alive.

## Backstage

WPF can't render on hidden desktops — Backstage gets a black window, full stop. So the UI detects its desktop and, outside a normal session, presents the same tool as a **text menu**: same manifest, same worker, same logs, same confirmations, with installed/latest versions in the listing, `U <num>` to queue an update (with a version pick) and `E <num>` to queue a silent repair. Only limitation: no mid-run cancel. Uninstalls warn if users are logged on. winget as SYSTEM is hit-or-miss: it ran on WSWA1ITG070, but don't count on it everywhere. The store-style apps don't depend on it.

## App quick reference

| App | Notes |
|---|---|
| ConnectWise Automate agent | Site MSI + MST transform from the share (the MST binds the site). Detect = LTService. Uninstall = ConnectWise's generic uninstaller, cached at install time. On freshly imaged PCs the MSI has failed with 1603 when run as part of a full Standard-profile run, then succeeded when run again alone (seen twice; cause not yet known). The install now writes a verbose installer log, copies the lines around the failure into the run log (the verbose log is deleted because it contains the site transform's server password), waits 90 seconds and tries once more. **Each install consumes an Automate seat — retire the old console record. Backstage uninstall cuts your own session.** |
| SentinelOne Agent | Runs the newest `S1-Install-<version>.exe` from `\\svazdfs001\systems$\Software\SentinelOne EDR\Windows EDR Installer` with no arguments, the same way it is run by hand from the Automate toolbox; it enrols the agent with no input. Do not add the usual `-t <token> -q` switches: this EXE rejects them with a "Command line option syntax error" box. In the Standard and Developer profiles. Detect = the SentinelAgent service or the agent's program folder. **Cannot be uninstalled from this tool**: anti-tamper needs the agent's passphrase from the SentinelOne console, so unchecking it only produces a failed step explaining that. |
| Cisco Secure Client | VPN module only (Umbrella lapsed). Our prebuilt silent bundle from the share. Detect = profile XML + service *exists* (not running — a stopped service isn't "uninstalled"). |
| Acrobat Reader / Pro | Same display name in Add/Remove, so both are keyed by ProductCode (Pro = `...FFFF...`, Reader = `...FF00...`). Pro needs no license to install; users sign in on their own profile. |
| MXAdmin | Downloads from **our own** MX (`randysww.mxvirtual.com`) — each MX serves its matching MXAdmin version. Never use a third-party MX found by search. |
| ZAC | winget (Zultys keeps the manifest current). ARP name is exactly 'ZAC'. |
| Node.js | Installs the current LTS (`OpenJS.NodeJS.LTS`). winget tracks an installed copy under its per-major id (`OpenJS.NodeJS.24`), so updates use the install-over-the-top path and the version dropdown merges both ids. Default update = newest LTS (a major jump); pick a 24.x entry to stay on the line. Uninstall via MSI registration. |
| Windows App, Windows Terminal | Provisioned for all users from the public winget catalog (see "Store-style apps"). Counted as installed when present for any user *or* provisioned. Detect by exact package name; loose wildcards match the wrong packages. Each user receives the app at their next sign-in. |
| Claude | Provisioned from Anthropic's evergreen MSIX URL; self-updates, so no Update button. Re-provisioning the same version on a repair is refused by Windows — logged as a warning, not a failure. |
| VC++ Redistributables | One checkbox = 2010/2012/2013/2015+ × both architectures. Microsoft renamed "2015-2022" to "v14" in new builds; detection accepts both. The version shown is the unified 2015+ x64 runtime. No Update button (custom install); a repair reinstalls all eight. |
| Office 2021 | Detect string is `*Office LTSC*2021*` — v1's pattern never matched (latent bug). |
| RPS and Reporting Center Shortcuts | Not software: every `.rdp` file in `\\svazdfs001\systems$\Software\RPS-ReportingCenter` is copied to the Public desktop, so all users of the machine see them. In the Standard and Developer profiles. Counted as installed when the Public desktop has an `RPS*.rdp` and a `Reporting Center*.rdp`. The wrench (repair) re-copies them, which is how to refresh stale shortcuts. Removing them needs no share. |
| winget itself | Persistent 0x8A15000F under an elevating admin account: sign in to the machine as that account once (see the winget account section). On the signed-in user's own account, source errors self-heal via the five-rung ladder. |

Full details for every app are in the manifest.

## For maintainers — pitfalls baked into the code

These each cost real debugging time; don't reintroduce them.

- Never do work or force rendering inside a WPF event handler — handlers return immediately and a timer does the work. Pumping the dispatcher in a handler crashes the app. (Network and winget work goes to a background runspace that a timer polls — that is how the latest-version lookup and the version dropdown load.)
- No `$script:` variables inside `GetNewClosure()` blocks — they silently become `$null`.
- Don't unwrap results from a background runspace with `.BaseObject`: on a wrapped hashtable PowerShell reads that as a key lookup and returns `$null`. Index the result directly.
- Helper functions return arrays plainly and callers wrap in `@()`. A `return ,$array` nests when the caller also wraps it — two package ids once reached winget glued together as one.
- Sort hashtables with `Sort-Object { $_.Name }`, never `-Property Name` (returns nulls, then PS 5.1's unstable sort scrambles the order).
- The UI detaches from its console and launches every native exe windowless — otherwise each child spawns a visible console window, and uninstalling Windows Terminal (the default console host on Win11) would kill the tool itself.
- The UI waits 3 seconds after the worker exits before reading the verdict — the final log write can race the exit.
- The wrench icon is vector path data in the UI (same grammar as SVG paths), so the scripts stay pure ASCII — no image files, no Unicode glyphs (the arrow in version labels is built at runtime from its character code).

## Status

The roster will keep growing as more roles come up for deployment (new apps = manifest entries, new roles = profiles). All 29 entries have now installed on real machines, including a full Standard-profile run on a freshly imaged PC (the ConnectWise agent needed a second run there; see its row). The ConnectWise agent uninstall has not been tested.

Confirmed on a real machine: the version display, the version dropdown appearing and listing versions, and a default (latest) Node update through the install-over-the-top path.

**Not yet run on Windows:**

- **Machine-wide provisioning of Windows App and Windows Terminal** — tested only in simulation. To confirm on a bench: a fresh install from `.\administrator` and from Backstage, that a normal user receives the app at sign-in, that missing frameworks (especially the Windows App Runtime) install correctly, and that an update reaches users who already have the app.
- An update to a version picked from the dropdown, and the console-mode version pick.
- The "try again?" prompt for a busy Windows Installer — the retry logic was tested in simulation; the prompt itself (window and text menu) has not been seen on Windows.

Remaining: bench those, push the build to GitHub; run the bat from the Automate Toolbox end-to-end once; bench the CW agent; pilot; then decommission v1.
