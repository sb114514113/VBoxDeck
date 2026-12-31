@echo off
chcp 65001 >nul
title VBoxDeck - Allow LAN firewall port 18888

REM Self-elevate to Administrator and add an inbound TCP rule for the bridge.
net session >nul 2>&1
if %errorlevel% neq 0 (
  echo Requesting administrator permission (UAC)...
  powershell.exe -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)

echo Adding inbound firewall rule for TCP 18888 ...
netsh advfirewall firewall add rule name="VBoxDeck 18888" dir=in action=allow protocol=TCP localport=18888
echo.
echo Done. If the rule already existed, Windows may report "Ok" again.
echo Now start the bridge with start-vbox-web-lan.cmd and open the
echo LAN URL printed in its window from your other device.
echo.
pause
