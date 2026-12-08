@echo off
title Basement speed test
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0SpeedLog.ps1" -Show
echo.
pause
