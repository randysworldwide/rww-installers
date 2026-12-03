@echo off
:: STAGE 3 of 4 - Windows runs this once on first boot, as SYSTEM, before anyone signs in.
:: OSDCloud copies this whole folder from the USB to C:\OSDCloud\Scripts\SetupComplete
:: and calls this file. All it does is start Install-RPSBaseline.ps1 from that folder.
:: If the script is not next to this file for any reason, it is looked for on the USB.

set "SCRIPT=%~dp0Install-RPSBaseline.ps1"
if not exist "%SCRIPT%" for %%D in (D E F G H I J K L M N O P Q R S T U V W X Y Z) do if exist "%%D:\OSDCloud\Config\Scripts\SetupComplete\Install-RPSBaseline.ps1" set "SCRIPT=%%D:\OSDCloud\Config\Scripts\SetupComplete\Install-RPSBaseline.ps1"
if not exist "%SCRIPT%" (
  echo Install-RPSBaseline.ps1 was not found.
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
