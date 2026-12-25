@echo off
rem Pide permiso de administrador y ejecuta Preparar-PC.ps1 desde la carpeta del kit.
net session >nul 2>&1
if %errorlevel% neq 0 (
    powershell.exe -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Preparar-PC.ps1" %*
echo.
pause
