@echo off
chcp 65001 >nul
cd /d "%~dp0"
title VBoxDeck - VirtualBox Windows Bridge (localhost only)
REM Local-only mode: listen on 127.0.0.1:18888. Extra args are passed through.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0vbox-bridge.ps1" -Port 18888 %*
if errorlevel 1 (
  echo.
  echo Bridge exited with an error. Press any key to close.
  pause >nul
)
