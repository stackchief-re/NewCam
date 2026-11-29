@echo off
rem Apply saved webcam settings (double-click me).
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0app\webcam-settings.ps1" apply %*
set "RC=%ERRORLEVEL%"
echo.
if not "%RC%"=="0" (
    echo [!] Restore finished with errors, code %RC%.
    pause
) else (
    ping -n 5 127.0.0.1 >nul
)