@echo off
REM =====================================================================
REM  RANDYS OSDCloud USB builder -- LOCAL / TEST launcher
REM  Opens the builder window from the files that sit next to this
REM  file (the two Build-OSDCloudUSB*.ps1 and the Payload folder). Nothing is downloaded from the rww-installers repo.
REM  Use it to try changes before pushing them to GitHub.
REM =====================================================================
setlocal

REM Strip the Mark-of-the-Web from the whole package (zip downloads carry it).
powershell -NoProfile -Command "Get-ChildItem -LiteralPath '%~dp0' -File -Recurse | Unblock-File -ErrorAction SilentlyContinue" >nul 2>&1

net session >nul 2>&1
if %errorlevel% neq 0 (
    echo Requesting elevation...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

if not exist "%~dp0Build-OSDCloudUSB-UI.ps1" (
    echo ERROR: Build-OSDCloudUSB-UI.ps1 is not next to this file.
    pause
    exit /b 2
)

powershell -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0Build-OSDCloudUSB-UI.ps1" -LocalTest
if %errorlevel% neq 0 pause
endlocal
