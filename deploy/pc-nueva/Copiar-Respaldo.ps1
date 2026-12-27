<#
.SYNOPSIS
    Copia el respaldo más reciente a un disco externo y comprueba la copia.
.DESCRIPTION
    Evita abrir la carpeta de respaldos con el Explorador: al pulsar «Continuar», Windows añade un permiso permanente a esa cuenta y
    Backup-Database.ps1 (-RequireRestrictedAcl) rechazaría desde entonces los respaldos diarios.
#>
[CmdletBinding()]
param([string]$CarpetaRespaldos = "", [string]$Destino = "")

$ErrorActionPreference = "Stop"
try {
    if ([string]::IsNullOrWhiteSpace($CarpetaRespaldos)) { $CarpetaRespaldos = (Get-Content -LiteralPath (Join-Path $PSScriptRoot "carpeta-respaldos.txt") -Raw -Encoding UTF8).Trim() }
    # Solo el que Backup-Database.ps1 dio por bueno: un .bak que falló RESTORE VERIFYONLY puede quedar como el más reciente.
    $rutaEstado = Join-Path $CarpetaRespaldos "_estado\gym-backup-status.json"
    if (-not (Test-Path -LiteralPath $rutaEstado)) { throw "Todavía no consta ningún respaldo diario en $CarpetaRespaldos. Avise a soporte." }
    $estado = Get-Content -LiteralPath $rutaEstado -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($estado.status -ne "OK") { throw "El último respaldo diario FALLÓ ($($estado.detail)). No se copió nada. Avise a soporte hoy mismo." }
    $respaldo = Get-Item -LiteralPath $estado.backupFile
    Write-Host "Último respaldo: $($respaldo.LastWriteTime.ToString('dd/MM/yyyy HH:mm')) ($([math]::Round($respaldo.Length / 1MB, 1)) MB)"
    if ($respaldo.LastWriteTime -lt (Get-Date).AddDays(-2)) { Write-Host "[AVISO] Tiene más de dos días: el respaldo diario puede estar fallando. Avise a soporte." -ForegroundColor Yellow }

    if ([string]::IsNullOrWhiteSpace($Destino)) {
        $discos = @(Get-CimInstance Win32_LogicalDisk | Where-Object { $_.DriveType -in 2, 3 -and $_.DeviceID -ne $env:SystemDrive -and $_.Size })
        if ($discos.Count -eq 0) { throw "Conecte el disco externo y vuelva a intentarlo." }
        foreach ($d in $discos) { Write-Host "  $($d.DeviceID) $($d.VolumeName) - $([math]::Round($d.FreeSpace / 1GB, 1)) GB libres" }
        $letra = (Read-Host "Letra del disco externo").Trim().TrimEnd(':').ToUpperInvariant()
        if (@($discos | Where-Object { $_.DeviceID -eq "${letra}:" }).Count -ne 1) { throw "'$letra' no es uno de los discos de la lista." }
        $Destino = "${letra}:\Respaldos-Gym"
    }
    New-Item -ItemType Directory -Path $Destino -Force | Out-Null
    $copia = Join-Path $Destino $respaldo.Name
    Copy-Item -LiteralPath $respaldo.FullName -Destination $copia -Force
    if ((Get-FileHash -LiteralPath $copia).Hash -ne (Get-FileHash -LiteralPath $respaldo.FullName).Hash) { throw "La copia no es idéntica al original. Repítala o use otro disco." }
    Write-Host "[OK] Copiado y comprobado: $copia" -ForegroundColor Green
    Write-Host "Expulse el disco y guárdelo bajo llave, fuera del gimnasio. Contiene datos personales y huellas."
    exit 0
} catch {
    Write-Host "[ERROR] $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
