@echo off
chcp 65001 >nul
powershell.exe -STA -NoProfile -ExecutionPolicy Bypass -File "%~dp0downloader.ps1"
if errorlevel 1 (
    echo.
    echo [Error] Launcher exited abnormally. Press any key to close...
    pause >nul
)
