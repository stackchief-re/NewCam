@echo off
rem Save current webcam settings to app\webcam-settings.json (double-click me).
rem Set the camera up in OBS first, then run this.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0app\webcam-settings.ps1" save %*
echo.
pause