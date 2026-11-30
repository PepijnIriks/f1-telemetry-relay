@echo off
REM F1 telemetry collector - double-click to start.
REM The first time on a computer it installs what is needed (Python, the Python packages)
REM and asks for the database login (stored in the Windows Credential Manager, never in a file).
REM After that it connects the Educloud VPN and starts the collector and the driver window.
REM   start.bat            normal: all game data is stored in the database on Educloud (pg-01)
REM   start.bat test       test the whole chain without the game: a fake game drives laps and its data IS
REM                        stored, with driver name TEST (so the dashboard group can leave it out)
setlocal
cd /d "%~dp0"
set MODE=%~1
title F1 Telemetry Collector %MODE%
set PYTHONPYCACHEPREFIX=%~dp0data\pycache

REM ---- 1. Python 3.10 or newer (the Microsoft Store placeholder "python" does not count)
python -c "import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)" >nul 2>nul
if not errorlevel 1 goto have_python
echo Python 3 is not installed on this computer (or it is too old).
set ANSWER=
set /p ANSWER=Install Python now? (y/n):
if /i not "%ANSWER%"=="y" goto no_python
winget install -e --id Python.Python.3.12 --accept-package-agreements --accept-source-agreements
echo.
echo Python is installed. Close this window and double-click start.bat again.
pause
exit /b 0
:have_python

REM ---- 2. The Python environment (.venv). Made again when it is missing or was copied from another computer.
:environment
if not exist .venv\Scripts\python.exe goto make_venv
.venv\Scripts\python.exe -c "import sys" >nul 2>nul
if errorlevel 1 goto make_venv
goto packages
:make_venv
if exist .venv rmdir /s /q .venv
echo Creating the Python environment (first time on this computer, takes a minute)...
python -m venv .venv
if errorlevel 1 goto venv_failed
.venv\Scripts\python.exe -m pip install --quiet --disable-pip-version-check --upgrade pip
:packages
.venv\Scripts\python.exe -m pip install --quiet --disable-pip-version-check -r requirements.txt
if errorlevel 1 goto packages_failed
call .venv\Scripts\activate.bat

REM ---- 3. Files of older versions (spool, exports, zips, logs) move into the folder data
python src\paths.py

REM ---- 4. Database login from the Windows Credential Manager (the first time on a computer: ask for it)
python src\secrets_store.py --check
if errorlevel 1 python src\setup_database.py

REM ---- 5. The Educloud VPN (the database pg-01 is only reachable through it). Name: VPN_NAME in config\config.env
set VPN=
for /f "tokens=1,* delims==" %%a in ('findstr /r /c:"^VPN_NAME=" config\config.env') do set VPN=%%b
if not defined VPN goto vpn_done
rasdial > "%TEMP%\f1vpn.txt" 2>nul
findstr /i /c:"%VPN%" "%TEMP%\f1vpn.txt" >nul 2>nul
if not errorlevel 1 goto vpn_on
echo Connecting the VPN "%VPN%"...
rasdial "%VPN%"
if errorlevel 1 goto vpn_failed
:vpn_on
echo [VPN] "%VPN%" is connected.
goto vpn_done
:vpn_failed
echo.
echo [VPN] "%VPN%" could not be connected (see the error number above; docs\EDUCLOUD.md explains them).
echo       The collector starts anyway: game data waits on this PC and is sent when the VPN works again.
echo       Connect it by hand: Windows Settings ^> Network ^& Internet ^> VPN ^> %VPN% ^> Connect.
echo.
:vpn_done

REM ---- 6. Test without the game: a fake game whose data is stored with driver TEST
set DRIVER_ARG=
if /i not "%MODE%"=="test" goto driver_window
start "F1 test - fake game" /min cmd /c "timeout /t 4 /nobreak >nul & python src\simulate.py --fast 4"
set DRIVER_ARG=--driver TEST

REM ---- 7. The small "F1 driver" window (click a name to change driver). Turn off with DRIVER_MENU=0 in config\config.env
:driver_window
findstr /r /c:"^DRIVER_MENU=0" config\config.env >nul 2>nul
if errorlevel 1 start "" pythonw src\driver_menu.py

python src\collector.py %DRIVER_ARG%
pause
exit /b 0

:no_python
echo Install Python 3 yourself from https://www.python.org/downloads/ (tick "Add python.exe to PATH"),
echo then double-click start.bat again.
pause
exit /b 1

:venv_failed
echo Creating the Python environment failed. Re-install Python (tick "Add python.exe to PATH") and try again.
pause
exit /b 1

:packages_failed
echo Installing the Python packages failed. Check the internet connection and double-click start.bat again.
pause
exit /b 1
