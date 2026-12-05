@echo off
rem ClaudeBridged one-click installer. Double-click this file. No admin rights needed.
setlocal
set "SRC=%~dp0"
echo Installing ClaudeBridged ...
powershell -NoProfile -ExecutionPolicy Bypass -Command "$ErrorActionPreference='Stop'; $z = Get-ChildItem -LiteralPath $env:SRC -Filter 'ClaudeBridged-runtime-*.zip' | Select-Object -First 1; if (-not $z) { throw 'The runtime zip is missing next to Install.cmd. Re-download the release.' }; & (Join-Path $env:SRC 'cc-install.ps1') -RuntimeZip $z.FullName"
if errorlevel 1 (
  echo.
  echo Install failed. Read the message above, then press any key to close.
  pause >nul
  exit /b 1
)
echo.
echo Install done. Starting first-run setup ...
call "%LOCALAPPDATA%\ClaudeBridged\bin\cc.cmd" setup
echo.
pause
