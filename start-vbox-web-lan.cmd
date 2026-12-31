@echo off
chcp 65001 >nul
cd /d "%~dp0"
title VBoxDeck - VirtualBox Windows Bridge (LAN)
REM Listen on all network adapters so phones / other PCs can open the console.
REM Run allow-lan-firewall.cmd once (as Administrator) if other devices cannot connect.
echo ============================================================
echo  VBoxDeck LAN mode: listening on 0.0.0.0:18888
echo  Only use on a trusted private network. See the warning in
echo  the PowerShell window and README-Windows.md.
echo ============================================================
echo.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0vbox-bridge.ps1" -Port 18888 -Lan %*
if errorlevel 1 (
  echo.
  echo Bridge exited with an error. Press any key to close.
  pause >nul
)
