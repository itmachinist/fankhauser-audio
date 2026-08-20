@echo off
setlocal
title Fankhauser Audio - Library Manager
cd /d "%~dp0"

set "LOGDIR=%APPDATA%\FankhauserAudio"
if not exist "%LOGDIR%" mkdir "%LOGDIR%"
set "LOG=%LOGDIR%\library.log"

echo.>>"%LOG%"
echo ===== %DATE% %TIME% launching via FankhauserLibrary.cmd =====>>"%LOG%"

powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0FankhauserLibrary.ps1" 2>>"%LOG%"
set "ERR=%ERRORLEVEL%"

if not "%ERR%"=="0" (
    echo.
    echo Failed to start. Exit code %ERR%
    echo Log file: %LOG%
    echo.
    echo Last log lines:
    echo ----------
    powershell.exe -NoProfile -Command "if (Test-Path -LiteralPath '%LOG%') { Get-Content -LiteralPath '%LOG%' -Tail 40 }"
    echo ----------
    pause
    exit /b %ERR%
)
