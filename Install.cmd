@echo off
title Basement Speed Logger setup
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0SpeedLog.ps1" -Install
