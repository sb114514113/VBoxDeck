@echo off
chcp 65001 >nul
cd /d "%~dp0"
title VBoxDeck - VirtualBox Windows Bridge (LAN)
REM Default: LAN mode (listen 0.0.0.0:18888) so phones / other PCs can connect.
REM For localhost-only use start-vbox-web-local.cmd. Extra args are passed through.
echo ============================================================
echo  VBoxDeck LAN mode: listening on 0.0.0.0:18888
echo  Other devices open the LAN URL printed below. One-time
echo  firewall setup: allow-lan-firewall.cmd
echo  Local-only mode: start-vbox-web-local.cmd
echo ============================================================
echo.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0vbox-bridge.ps1" -Port 18888 -Lan %*
if errorlevel 1 (
  echo.
  echo Bridge exited with an error. Press any key to close.
  pause >nul
)
