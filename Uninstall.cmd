@echo off
title Remove Basement Speed Logger
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0SpeedLog.ps1" -Uninstall
