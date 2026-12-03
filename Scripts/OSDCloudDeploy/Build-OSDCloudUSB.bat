@echo off
REM =====================================================================
REM  RANDYS OSDCloud USB builder -- PRODUCTION launcher
REM  This one file is all a tech needs. It downloads the current
REM  builder (Scripts\OSDCloudDeploy in the rww-installers repo, main
REM  branch) into %TEMP%\RWW-OSDCloudUSB\Package and opens its window
REM  as administrator. Because it always pulls from GitHub, updating
REM  the repo updates every tech's builder.
REM  If the download fails but an earlier copy exists, that copy runs
REM  and says so.
REM  To run the files sitting in this folder instead (local testing,
REM  or before they are on GitHub), use Build-OSDCloudUSB-Test.bat.
REM =====================================================================
setlocal
set "ZIPURL=https://github.com/randysworldwide/rww-installers/archive/refs/heads/main.zip"
set "SUBPATH=Scripts\OSDCloudDeploy"
set "APPDIR=%TEMP%\RWW-OSDCloudUSB"
set "PKG=%APPDIR%\Package"

REM Strip the Mark-of-the-Web so the Open File warning cannot fire again on the elevation relaunch.
powershell -NoProfile -Command "Get-ChildItem -LiteralPath '%~dp0' -File | Unblock-File -ErrorAction SilentlyContinue" >nul 2>&1

net session >nul 2>&1
if %errorlevel% neq 0 (
    echo Requesting elevation...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

if not exist "%APPDIR%" mkdir "%APPDIR%"

echo Fetching the latest USB builder from GitHub...
REM Download the repo zip, unpack it, and swap the OSDCloudUSB folder in only if all of that worked.
powershell -NoProfile -ExecutionPolicy Bypass -Command ^
  "$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue';" ^
  "[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12;" ^
  "try {" ^
  "  Remove-Item '%APPDIR%\repo', '%APPDIR%\repo.zip' -Recurse -Force -ErrorAction SilentlyContinue;" ^
  "  Invoke-WebRequest -Uri '%ZIPURL%' -OutFile '%APPDIR%\repo.zip' -UseBasicParsing;" ^
  "  Expand-Archive -Path '%APPDIR%\repo.zip' -DestinationPath '%APPDIR%\repo' -Force;" ^
  "  $src = Join-Path (Get-ChildItem '%APPDIR%\repo' -Directory | Select-Object -First 1).FullName '%SUBPATH%';" ^
  "  if (-not (Test-Path (Join-Path $src 'Build-OSDCloudUSB-UI.ps1'))) { throw 'the repository has no %SUBPATH% folder yet' };" ^
  "  Remove-Item '%PKG%' -Recurse -Force -ErrorAction SilentlyContinue;" ^
  "  Move-Item -LiteralPath $src -Destination '%PKG%';" ^
  "  Get-ChildItem '%PKG%' -Recurse -File | Unblock-File;" ^
  "  Remove-Item '%APPDIR%\repo', '%APPDIR%\repo.zip' -Recurse -Force -ErrorAction SilentlyContinue; exit 0 }" ^
  "catch { Write-Host ('  Download failed: ' + $_.Exception.Message); exit 1 }"

if %errorlevel% neq 0 (
    if exist "%PKG%\Build-OSDCloudUSB-UI.ps1" (
        echo.
        echo WARNING: could not fetch the latest version -- running the
        echo previously downloaded copy instead.
        echo.
    ) else (
        echo.
        echo ERROR: could not download the USB builder and no previous copy
        echo exists on this PC. Check access to github.com.
        echo To run local files instead, use Build-OSDCloudUSB-Test.bat.
        pause
        exit /b 2
    )
)

REM The window takes over from here. This console only stays to show start-up errors.
powershell -NoProfile -STA -ExecutionPolicy Bypass -File "%PKG%\Build-OSDCloudUSB-UI.ps1"
if %errorlevel% neq 0 pause
endlocal
