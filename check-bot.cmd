@echo off
chcp 65001 >nul
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0check-bot.ps1"
echo.
echo Press any key to close this window.
pause >nul
