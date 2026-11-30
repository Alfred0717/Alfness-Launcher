@echo off
setlocal
set "PS1=%~dp0sign.ps1"

if not exist "%PS1%" (
    echo [ERROR] sign.ps1 not found
    pause
    exit /b 1
)

powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%PS1%" %*
set "RC=%ERRORLEVEL%"
echo.
if not "%RC%"=="0" echo [ERROR] signing failed, code %RC%
pause
exit /b %RC%
