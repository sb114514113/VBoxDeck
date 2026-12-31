@echo off
chcp 65001 >nul
cd /d "%~dp0"
title VBoxDeck - 重置网页访问密码

net session >nul 2>&1
if %errorlevel% neq 0 (
  echo Requesting administrator permission (UAC)...
  powershell.exe -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)

echo ============================================================
echo  VBoxDeck password reset
echo  按提示输入两次新密码；密码至少 6 个字符，输入时不显示。
echo ============================================================
echo.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0vbox-bridge.ps1" -SetPassword
if errorlevel 1 (
  echo.
  echo Password reset failed. Press any key to close.
  pause >nul
  exit /b 1
)
echo.
echo 密码已更新。若桥接正在运行，请关闭旧的桥接窗口后重新启动。
pause
