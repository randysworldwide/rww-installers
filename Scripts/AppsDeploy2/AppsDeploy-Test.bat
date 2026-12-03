@echo off
REM =====================================================================
REM  RWW Apps Deploy v2 -- LOCAL TEST launcher
REM  Runs the UI/worker/manifest .ps1 files sitting in THIS folder,
REM  exactly as they are -- nothing is downloaded, GitHub is never
REM  touched. Edit the files here, run this, iterate. Window titles and
REM  the run log are stamped "(LOCAL TEST MODE)".
REM  Test logs go to C:\ProgramData\RWW\AppsDeployTest\Logs\ so they
REM  never mix with production run logs.
REM =====================================================================
cd /d "%~dp0"

REM Strip the Mark-of-the-Web that zip extraction tags onto these files.
REM Without this, the Open File security warning fires TWICE: once when
REM the tech runs this .bat, and again when the elevation relaunch below
REM re-opens the same still-marked file. Unblocking here means the
REM warning can only ever appear on the very first launch.
powershell -NoProfile -Command "Get-ChildItem -LiteralPath '%~dp0' -File | Unblock-File -ErrorAction SilentlyContinue" >nul 2>&1

net session >nul 2>&1
if %errorlevel% neq 0 (
    echo Requesting elevation...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

echo Running in LOCAL TEST MODE -- no GitHub involved, everything runs from:
echo   %~dp0
echo.

powershell -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0AppsDeploy-UI.ps1" -LocalTest

REM The UI minimizes this console itself once it starts. On a clean exit
REM the console just closes with the app; only an ERROR keeps it open so
REM the message stays readable (restore it from the taskbar).
if not "%errorlevel%"=="0" (
    echo.
    echo Apps Deploy exited with code %errorlevel%.
    pause
)
