@echo off
rem fltmc solo funciona elevado; "net session" falla tambien si el servicio Servidor esta detenido.
fltmc >nul 2>&1
if %errorlevel% neq 0 (
    set "GYM_ESTE=%~f0"
    powershell.exe -NoProfile -Command "Start-Process -FilePath $env:GYM_ESTE -Verb RunAs"
    exit /b
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Copiar-Respaldo.ps1"
echo.
pause
