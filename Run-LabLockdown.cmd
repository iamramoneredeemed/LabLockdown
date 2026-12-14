@echo off
:: Right-click this file > "Run as administrator".
:: Extra options can be added after the script name below, for example:
::   -CreateLocalAccount -SleepMinutes 30 -WallpaperPath "%~dp0wallpaper.jpg"

net session >nul 2>&1
if %errorlevel% neq 0 (
    echo.
    echo  Please right-click Run-LabLockdown.cmd and choose "Run as administrator".
    echo.
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0LabLockdown.ps1"
echo.
pause
