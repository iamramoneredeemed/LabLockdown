@echo off
:: Right-click this file > "Run as administrator" to undo LabLockdown on this PC.

net session >nul 2>&1
if %errorlevel% neq 0 (
    echo.
    echo  Please right-click Remove-LabLockdown.cmd and choose "Run as administrator".
    echo.
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0LabLockdown.ps1" -Remove
echo.
pause
