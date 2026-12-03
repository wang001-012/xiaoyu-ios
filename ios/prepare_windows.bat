@echo off
chcp 65001 >nul
cd /d "%~dp0"
start "" /wait powershell -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0prepare_windows.ps1"
if errorlevel 1 pause
