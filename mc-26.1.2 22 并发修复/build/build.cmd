@echo off
setlocal
cd /d "%~dp0.."

set "CSC=%WINDIR%\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if not exist "%CSC%" set "CSC=%WINDIR%\Microsoft.NET\Framework\v4.0.30319\csc.exe"
if not exist "%CSC%" (
    echo [ERROR] 找不到 C# 编译器 csc.exe
    pause
    exit /b 1
)

echo 正在把脚本打包进 Alfness-Launcher.exe ...
echo   嵌入: McLauncher.ps1 / AlfnessOverlay.ps1 / config.ini / README.md / start-minecraft.bat
echo   不嵌入: 介绍.md
"%CSC%" /nologo /target:exe /optimize+ /out:Alfness-Launcher.exe ^
    /resource:McLauncher.ps1,McLauncher.ps1 ^
    /resource:AlfnessOverlay.ps1,AlfnessOverlay.ps1 ^
    /resource:config.ini,config.ini ^
    /resource:README.md,README.md ^
    /resource:start-minecraft.bat,start-minecraft.bat ^
    build\Program.cs

if errorlevel 1 (
    echo [ERROR] 编译失败
    pause
    exit /b 1
)

echo.
echo 完成: Alfness-Launcher.exe
dir /b Alfness-Launcher.exe
pause
