@echo off
rem fltmc solo funciona elevado; "net session" falla tambien si el servicio Servidor esta detenido.
fltmc >nul 2>&1
if %errorlevel% neq 0 (
    set "GYM_ESTE=%~f0"
    rem Antes de pedir permiso de administrador: en una USB o en la red cualquiera podria haber cambiado estos archivos.
    powershell.exe -NoProfile -Command "try { $u = New-Object IO.DriveInfo $env:GYM_ESTE } catch { $u = $null }; if ($null -eq $u -or $u.DriveType -ne 'Fixed') { Write-Host 'Copie la carpeta KIT-GYM completa a C:\ y abra INSTALAR.cmd desde ahi.'; exit 1 }; $ErrorActionPreference = 'Stop'; Start-Process -FilePath $env:GYM_ESTE -Verb RunAs"
    if errorlevel 1 pause
    exit /b
)
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Preparar-PC.ps1" %*
echo.
pause
