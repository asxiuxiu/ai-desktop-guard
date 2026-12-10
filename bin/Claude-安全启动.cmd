@echo off
chcp 65001 >nul
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0..\launcher.ps1" -Action launch -App claude -PauseOnExit
