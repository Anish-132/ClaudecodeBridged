@echo off
rem ClaudeBridged temporary mode. Double-click. No admin rights needed.
rem Everything (runtime, keys, logs) stays in the "portable" folder next to this file.
rem No install, no PATH change. To remove it all, close this window and delete this folder.
setlocal
set "SRC=%~dp0"
set "CCB_HOME=%~dp0portable"
if exist "%CCB_HOME%\python\python.exe" goto run
echo First run: unpacking into the portable folder. This takes a minute, one time only.
powershell -NoProfile -ExecutionPolicy Bypass -Command "$ErrorActionPreference='Stop'; $z = Get-ChildItem -LiteralPath $env:SRC -Filter 'ClaudeBridged-runtime-*.zip' | Select-Object -First 1; if (-not $z) { throw 'The runtime zip is missing next to Run-Temporary.cmd. Re-download the release.' }; & (Join-Path $env:SRC 'cc-install.ps1') -Root $env:CCB_HOME -RuntimeZip $z.FullName -SkipPath"
if errorlevel 1 goto failed
:run
if exist "%CCB_HOME%\keys\*.keys" goto start
powershell -NoProfile -ExecutionPolicy Bypass -File "%CCB_HOME%\app\cc.ps1" setup
goto done
:start
powershell -NoProfile -ExecutionPolicy Bypass -File "%CCB_HOME%\app\cc.ps1"
goto done
:failed
echo.
echo Setup failed. Read the message above, then press any key to close.
pause >nul
exit /b 1
:done
echo.
echo Finished. To remove everything, delete this folder.
pause
