@echo off
REM F1 rig setup - double-click. Sets up the Educloud VPN on this game PC and checks the database.
REM Windows asks for administrator rights (needed for the VPN settings). Safe to run again.
REM The steps are in setup-rig.ps1; afterwards the collector starts as the normal user if you chose it.
setlocal
cd /d "%~dp0"
if exist data\setup-choice.txt del data\setup-choice.txt
powershell -NoProfile -Command "Start-Process powershell -Verb RunAs -Wait -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File','\"%~dp0setup-rig.ps1\"'"
if errorlevel 1 (
    echo Administrator rights were not given. Double-click setup-rig.bat again and click Yes.
    pause
    exit /b 1
)
if not exist data\setup-choice.txt exit /b 0
set CHOICE=
set /p CHOICE=<data\setup-choice.txt
del data\setup-choice.txt
if "%CHOICE%"=="1" start "F1 collector (test)" "%~dp0start.bat" test
if "%CHOICE%"=="2" start "F1 collector" "%~dp0start.bat"
exit /b 0
