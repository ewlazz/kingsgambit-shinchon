@echo off
cd /d "%~dp0"
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0kakao-poll.ps1" -Mode AutoPrepare
pause
