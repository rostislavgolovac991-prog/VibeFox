@echo off
chcp 65001 >nul
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0bot.ps1"
echo.
echo Bot stopped. Press any key to close this window.
pause >nul
