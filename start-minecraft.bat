@echo off
setlocal EnableExtensions
cd /d "%~dp0"
title Minecraft Launcher

set "LAUNCHER=%~dp0McLauncher.ps1"

if not exist "%LAUNCHER%" (
    echo [ERROR] McLauncher.ps1 not found next to this .bat
    echo.
    ping -n 31 127.0.0.1 >nul
    exit /b 1
)

where pwsh.exe >nul 2>&1
if not errorlevel 1 (
    pwsh.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%LAUNCHER%" %*
) else (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%LAUNCHER%" %*
)

set "RC=%ERRORLEVEL%"
if not "%RC%"=="0" (
    echo.
    echo [ERROR] launcher exited with code %RC%
    echo [HINT ] log: %~dp0logs\launcher-*.log
    echo [HINT ] window stays open 60s (pause does not work when stdin is redirected)
    echo.
    ping -n 61 127.0.0.1 >nul
)

exit /b %RC%
