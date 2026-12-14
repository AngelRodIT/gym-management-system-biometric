<#
.SYNOPSIS
    Script seguro de PowerShell para automatización de respaldos verificados, alertas y gestión de retención.
.DESCRIPTION
    Ejecuta el respaldo completo de la base de datos SistemaGimnasio mediante sqlcmd con -b y
    scripts/backup-database.sql (que ejecuta BACKUP DATABASE WITH CHECKSUM y RESTORE VERIFYONLY).
    La política de retención únicamente se aplica si sqlcmd existe, finaliza con código 0,
    confirma los marcadores BACKUP_VERIFIED=OK y BACKUP_FILE, y el archivo .bak existe en disco
    con tamaño mayor a cero. Cualquier fallo detiene la tarea con código de salida != 0,
    conserva todas las copias anteriores y dispara alertas operativas (Event Log y script opcional).
.PARAMETER ServerInstance
    Instancia de SQL Server (por defecto '.\SQLEXPRESS01').
.PARAMETER DatabaseName
    Nombre de la base de datos (por defecto 'SistemaGimnasio').
.PARAMETER BackupDirectory
    Directorio obligatorio donde se almacenarán los archivos .bak.
.PARAMETER RetentionDays
    Número de días de retención para archivos de respaldo (por defecto 14, mínimo 1).
.PARAMETER SqlcmdPath
    Ruta explícita opcional a sqlcmd.exe. Si se omite, se busca en PATH y rutas estándar de SQL Server.
.PARAMETER LogPath
    Ruta opcional de archivo de bitácora donde se registran resultados (no se escribe en -WhatIf).
.PARAMETER AlertScriptPath
    Ruta opcional a un script PowerShell de notificación invocado únicamente si la tarea falla
    (no se ejecuta en -WhatIf). Recibe -Subject, -Message, -ServerInstance, -DatabaseName y -TimestampUtc.
.PARAMETER RequireRestrictedAcl
    Si se especifica, falla de forma cerrada cuando el directorio de destino concede permisos
    Allow a grupos amplios (Everyone, BUILTIN\Users o Authenticated Users).
.PARAMETER WhatIf
    Modo simulado; describe las acciones sin modificar el sistema de archivos, la base de datos ni el visor de eventos.
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts/Backup-Database.ps1 -BackupDirectory "D:\Backups\Gym" -WhatIf
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts/Backup-Database.ps1 -BackupDirectory "D:\Backups\Gym" -RetentionDays 14 -RequireRestrictedAcl
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$ServerInstance = ".\SQLEXPRESS01",
    [string]$DatabaseName = "SistemaGimnasio",
    [string]$BackupDirectory = "",
    [int]$RetentionDays = 14,
    [string]$SqlcmdPath = "",
    [string]$LogPath = "",
    [string]$AlertScriptPath = "",
    [switch]$RequireRestrictedAcl
)

$ErrorActionPreference = "Stop"

$script:EventLogName = "Application"
$script:EventLogSource = "GymSystemBackup"
$script:EventIdSuccess = 1000
$script:EventIdFailure = 1001

function Write-BackupLog {
    param(
        [string]$Level,
        [string]$Message
    )
    if ([string]::IsNullOrWhiteSpace($LogPath) -or $WhatIfPreference) {
        return
    }
    try {
        $logParent = Split-Path -Parent $LogPath
        if (-not [string]::IsNullOrWhiteSpace($logParent) -and -not (Test-Path -LiteralPath $logParent)) {
            New-Item -ItemType Directory -Path $logParent -Force | Out-Null
        }
        $ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        Add-Content -LiteralPath $LogPath -Value "[$ts] [$Level] $Message" -Encoding UTF8
    } catch {
        Write-Warning "No se pudo escribir en la bitácora '$LogPath': $($_.Exception.Message)"
    }
}

function Write-BackupEventLog {
    param(
        [ValidateSet("Information", "Error")]
        [string]$EntryType,
        [int]$EventId,
        [string]$Message
    )
    if ($WhatIfPreference) {
        return
    }
    try {
        $sourceReady = $false
        try {
            $sourceReady = [System.Diagnostics.EventLog]::SourceExists($script:EventLogSource)
        } catch {
            $sourceReady = $false
        }

        if (-not $sourceReady) {
            try {
                [System.Diagnostics.EventLog]::CreateEventSource($script:EventLogSource, $script:EventLogName)
                $sourceReady = $true
            } catch {
                $sourceReady = $false
            }
        }

        if ($sourceReady) {
            Write-EventLog -LogName $script:EventLogName -Source $script:EventLogSource -EntryType $EntryType -EventId $EventId -Message $Message
            return
        }

        # Respaldo sin elevación en Windows: registra en el log Application vía WScript.Shell
        $wsh = New-Object -ComObject WScript.Shell
        $wshLevel = if ($EntryType -eq "Error") { 1 } else { 4 }
        $wsh.LogEvent($wshLevel, "[$($script:EventLogSource) EventId=$EventId] $Message") | Out-Null
    } catch {
        Write-Warning "No se pudo registrar el evento $EventId en el Visor de Eventos de Windows: $($_.Exception.Message)"
    }
}

function Send-BackupFailureAlert {
    param(
        [string]$FailureMessage
    )
    if ($WhatIfPreference) {
        return
    }

    $utcNow = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    $subject = "[ALERTA RESPALDO] Fallo en respaldo de $DatabaseName ($ServerInstance)"
    $fullMessage = "Fecha UTC: $utcNow`r`nInstancia: $ServerInstance`r`nBase de datos: $DatabaseName`r`nDestino: $BackupDirectory`r`nDetalle: $FailureMessage`r`nAccion de proteccion: No se aplico retencion; las copias anteriores se conservaron intactas."

    Write-BackupLog -Level "ERROR" -Message "$subject :: $FailureMessage"
    Write-BackupEventLog -EntryType "Error" -EventId $script:EventIdFailure -Message $fullMessage

    if (-not [string]::IsNullOrWhiteSpace($AlertScriptPath) -and (Test-Path -LiteralPath $AlertScriptPath -PathType Leaf)) {
        try {
            Write-Host "  Invocando script de alerta '$AlertScriptPath'..." -ForegroundColor Yellow
            & $AlertScriptPath `
                -Subject $subject `
                -Message $fullMessage `
                -ServerInstance $ServerInstance `
                -DatabaseName $DatabaseName `
                -TimestampUtc $utcNow
        } catch {
            Write-Warning "El script de alerta '$AlertScriptPath' falló al notificar: $($_.Exception.Message)"
            Write-BackupLog -Level "WARN" -Message "Fallo al ejecutar script de alerta '$AlertScriptPath': $($_.Exception.Message)"
        }
    }
}

function Get-BroadBackupDirectoryPrincipals {
    param(
        [string]$Path
    )
    $broadSids = @{
        "S-1-1-0"      = "Everyone (S-1-1-0)"
        "S-1-5-32-545" = "BUILTIN\Users (S-1-5-32-545)"
        "S-1-5-11"     = "Authenticated Users (S-1-5-11)"
    }

    $detected = New-Object System.Collections.Generic.List[string]
    try {
        $acl = Get-Acl -LiteralPath $Path
        foreach ($rule in $acl.Access) {
            if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) {
                continue
            }
            try {
                $sidValue = $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
                if ($broadSids.ContainsKey($sidValue)) {
                    $label = "$($broadSids[$sidValue]) [$($rule.FileSystemRights)]"
                    if (-not $detected.Contains($label)) {
                        $detected.Add($label)
                    }
                }
            } catch {
                continue
            }
        }
    } catch {
        Write-Warning "No se pudo inspeccionar la ACL NTFS de '$Path': $($_.Exception.Message)"
    }

    return @($detected)
}

Write-Host "====================================================" -ForegroundColor Cyan
Write-Host " Gym System - Operación Segura de Respaldo y Retención" -ForegroundColor Cyan
Write-Host " Instancia:  $ServerInstance" -ForegroundColor Cyan
Write-Host " Base Datos: $DatabaseName" -ForegroundColor Cyan
Write-Host " Retención:  $RetentionDays días" -ForegroundColor Cyan
Write-Host "====================================================" -ForegroundColor Cyan

try {
    # 1. Validar parámetros obligatorios y guardrails (falla cerrado)
    if ([string]::IsNullOrWhiteSpace($BackupDirectory)) {
        throw "Debe especificar un directorio de destino para el respaldo mediante el parámetro -BackupDirectory."
    }

    if ($BackupDirectory -match '[''"]') {
        throw "La ruta especificada en -BackupDirectory ('$BackupDirectory') no debe contener comillas simples ni dobles."
    }

    if ([string]::IsNullOrWhiteSpace($DatabaseName) -or -not $DatabaseName.Equals("SistemaGimnasio", [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "El parámetro -DatabaseName ('$DatabaseName') debe corresponder a 'SistemaGimnasio', que es la base protegida por scripts/backup-database.sql."
    }

    if ($RetentionDays -lt 1) {
        throw "El parámetro -RetentionDays debe ser un entero mayor o igual a 1 (valor recibido: $RetentionDays)."
    }

    if (-not [string]::IsNullOrWhiteSpace($AlertScriptPath) -and -not (Test-Path -LiteralPath $AlertScriptPath -PathType Leaf)) {
        throw "No se encontró el script de alerta especificado en -AlertScriptPath ('$AlertScriptPath')."
    }

    # Validar sintaxis y formato de la ruta de destino sin alterar el sistema de archivos
    $resolvedBackupDir = ""
    try {
        $resolvedBackupDir = [System.IO.Path]::GetFullPath($BackupDirectory)
    } catch {
        throw "La ruta especificada en -BackupDirectory ('$BackupDirectory') no tiene un formato válido: $($_.Exception.Message)"
    }

    if ($resolvedBackupDir.Length -gt 3) {
        $resolvedBackupDir = $resolvedBackupDir.TrimEnd('\')
    }

    # 2. Resolver ruta del script SQL de respaldo
    $scriptDir = $PSScriptRoot
    if (-not $scriptDir) { $scriptDir = (Get-Location).Path }
    $sqlScriptPath = Join-Path $scriptDir "backup-database.sql"

    if (-not (Test-Path -LiteralPath $sqlScriptPath -PathType Leaf)) {
        throw "No se encontró el script SQL base en '$sqlScriptPath'."
    }

    # 3. Localizar sqlcmd en el sistema
    $sqlcmdExe = $null
    if (-not [string]::IsNullOrWhiteSpace($SqlcmdPath)) {
        if (-not (Test-Path -LiteralPath $SqlcmdPath -PathType Leaf)) {
            throw "No se encontró el ejecutable indicado en -SqlcmdPath ('$SqlcmdPath'). Se aborta antes de aplicar retención."
        }
        $sqlcmdExe = (Resolve-Path -LiteralPath $SqlcmdPath).Path
    } else {
        $sqlcmdCmd = Get-Command "sqlcmd.exe" -ErrorAction SilentlyContinue
        if ($sqlcmdCmd) {
            $sqlcmdExe = $sqlcmdCmd.Source
        } else {
            # Búsqueda en rutas estándar de SQL Server
            $standardPaths = @(
                "${env:ProgramFiles}\Microsoft SQL Server\Client SDK\ODBC\180\Tools\Binn\sqlcmd.exe",
                "${env:ProgramFiles}\Microsoft SQL Server\Client SDK\ODBC\170\Tools\Binn\sqlcmd.exe",
                "${env:ProgramFiles}\Microsoft SQL Server\Client SDK\ODBC\130\Tools\Binn\sqlcmd.exe",
                "${env:ProgramFiles(x86)}\Microsoft SQL Server\Client SDK\ODBC\130\Tools\Binn\sqlcmd.exe",
                "${env:ProgramFiles}\Microsoft SQL Server\110\Tools\Binn\sqlcmd.exe"
            )
            foreach ($p in $standardPaths) {
                if (Test-Path -LiteralPath $p -PathType Leaf) {
                    $sqlcmdExe = $p
                    break
                }
            }
        }
    }

    if (-not $sqlcmdExe) {
        if ($WhatIfPreference) {
            Write-Warning "No se encontró 'sqlcmd.exe' en el PATH ni en las rutas estándar. En ejecución real (sin -WhatIf) la tarea fallará de forma cerrada y conservará las copias anteriores."
        } else {
            Write-Warning "No se encontró 'sqlcmd.exe' en el PATH ni en las rutas estándar; el paso de respaldo fallará de forma cerrada."
        }
    }

    # 4. Preparar argumentos para sqlcmd (siempre con -b para abortar en errores SQL y BackupFolder explícito)
    $sqlcmdBackupFolderArg = $resolvedBackupDir -replace '\\$', '\\'
    $sqlcmdArgs = @(
        "-S", $ServerInstance,
        "-E",
        "-b",
        "-i", $sqlScriptPath,
        "-v", "BackupFolder=`"$sqlcmdBackupFolderArg`""
    )

    Write-Host "`n[Paso 1] Comando de respaldo y verificación preparado:" -ForegroundColor Yellow
    $displayExe = if ($sqlcmdExe) { $sqlcmdExe } else { "sqlcmd.exe" }
    $cmdString = "`"$displayExe`" " + ($sqlcmdArgs -join " ")
    Write-Host "  $cmdString" -ForegroundColor White

    # 5. Creación del directorio protegida bajo ShouldProcess (WhatIf no crea carpetas ni altera FS)
    if (-not (Test-Path -LiteralPath $BackupDirectory)) {
        if ($PSCmdlet.ShouldProcess($BackupDirectory, "Crear directorio de respaldo")) {
            New-Item -ItemType Directory -Path $BackupDirectory -Force | Out-Null
            Write-Host "  Directorio de respaldo creado: $BackupDirectory" -ForegroundColor DarkGray
        }
    }

    # 5b. Verificar restricciones de acceso NTFS en el directorio de destino si ya existe
    if (Test-Path -LiteralPath $BackupDirectory) {
        $broadPrincipals = @(Get-BroadBackupDirectoryPrincipals -Path $BackupDirectory)
        if ($broadPrincipals.Count -gt 0) {
            $aclDetail = "El directorio de respaldo '$BackupDirectory' otorga permisos Allow amplios a: $($broadPrincipals -join ', ')."
            if ($RequireRestrictedAcl) {
                if ($WhatIfPreference) {
                    Write-Warning "[WhatIf] $aclDetail Con -RequireRestrictedAcl en ejecución real la tarea fallará antes de respaldar o aplicar retención."
                } else {
                    throw "ERROR DE SEGURIDAD DE DESTINO: $aclDetail Restrinja las ACL NTFS (ver Docs/OPERATIONS.md). No se ejecutó respaldo ni retención."
                }
            } else {
                Write-Warning "$aclDetail Se recomienda restringir las ACL NTFS y activar -RequireRestrictedAcl (ver Docs/OPERATIONS.md)."
            }
        } else {
            Write-Host "  [ACL OK] No se detectaron permisos Allow amplios (Everyone/Users/Authenticated Users) en '$BackupDirectory'." -ForegroundColor Green
        }
    } else {
        Write-Host "  [ACL] El directorio '$BackupDirectory' aún no existe en disco; valide las ACL NTFS al crearlo (ver Docs/OPERATIONS.md)." -ForegroundColor Gray
    }

    # 6. Invocación de sqlcmd estrictamente condicionada a ShouldProcess y falla cerrada si falta sqlcmd o falla verificación
    $backupVerified = $false
    $createdBackupPath = $null
    $createdBackupBytes = 0
    $backupStopwatch = [System.Diagnostics.Stopwatch]::StartNew()

    if ($PSCmdlet.ShouldProcess($DatabaseName, "Ejecutar respaldo completo con sqlcmd hacia '$BackupDirectory'")) {
        if ($sqlcmdExe) {
            Write-Host "`nEjecutando respaldo y verificación (sqlcmd -b)..." -ForegroundColor Green
            $previousErrorAction = $ErrorActionPreference
            $sqlcmdOutput = @()
            $sqlcmdExitCode = 1
            try {
                $ErrorActionPreference = "Continue"
                $sqlcmdOutput = & $sqlcmdExe @sqlcmdArgs 2>&1
                $sqlcmdExitCode = $LASTEXITCODE
            } finally {
                $ErrorActionPreference = $previousErrorAction
            }

            $outputLines = New-Object System.Collections.Generic.List[string]
            foreach ($item in $sqlcmdOutput) {
                $textLine = if ($item -is [System.Management.Automation.ErrorRecord]) {
                    $item.Exception.Message
                } else {
                    $item.ToString()
                }
                $outputLines.Add($textLine)
                Write-Host "  $textLine"
            }

            if ($sqlcmdExitCode -ne 0) {
                throw "sqlcmd finalizó con código de error $sqlcmdExitCode. El respaldo o RESTORE VERIFYONLY falló; se conservan todas las copias anteriores."
            }

            $verifiedMarker = $outputLines | Where-Object { $_ -match '^\s*BACKUP_VERIFIED=OK\s*$' } | Select-Object -First 1
            $fileMarker = $outputLines | Where-Object { $_ -match '^\s*BACKUP_FILE=(.+)$' } | Select-Object -First 1

            if (-not $verifiedMarker -or -not $fileMarker) {
                throw "La salida de sqlcmd no confirmó la verificación del respaldo (faltan marcadores BACKUP_VERIFIED=OK y/o BACKUP_FILE). Se aborta antes de aplicar retención."
            }

            $createdBackupPath = ([regex]::Match($fileMarker, '^\s*BACKUP_FILE=(.+)$')).Groups[1].Value.Trim()
            if (-not (Test-Path -LiteralPath $createdBackupPath -PathType Leaf)) {
                throw "El archivo de respaldo reportado ('$createdBackupPath') no existe en disco tras sqlcmd. Se aborta antes de aplicar retención."
            }

            $createdBackupInfo = Get-Item -LiteralPath $createdBackupPath
            if ($createdBackupInfo.Length -le 0) {
                throw "El archivo de respaldo generado ('$createdBackupPath') tiene tamaño 0 bytes. Se aborta antes de aplicar retención."
            }

            $expectedDirNorm = $resolvedBackupDir.TrimEnd('\')
            $actualDirNorm = [System.IO.Path]::GetFullPath($createdBackupInfo.DirectoryName).TrimEnd('\')
            if (-not $actualDirNorm.Equals($expectedDirNorm, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "El archivo de respaldo generado ('$createdBackupPath') no reside en el directorio esperado ('$resolvedBackupDir'). Se aborta antes de aplicar retención."
            }

            $backupVerified = $true
            $createdBackupBytes = $createdBackupInfo.Length
            $backupStopwatch.Stop()
            Write-Host "  [VERIFICADO] Nuevo respaldo confirmado en disco: $($createdBackupInfo.FullName) ($createdBackupBytes bytes, $([math]::Round($backupStopwatch.Elapsed.TotalSeconds, 2)) s)." -ForegroundColor Green
        } else {
            throw "No se encontró 'sqlcmd.exe' en el PATH ni en las rutas estándar de SQL Server. La tarea falla de forma cerrada y NO se aplicará retención para conservar las copias anteriores."
        }
    } else {
        $backupStopwatch.Stop()
        Write-Host "[WhatIf] Operación de respaldo y verificación simulada con éxito (sin cambios en FS ni DB)." -ForegroundColor Gray
    }

    # 7. Política de retención: barrera estricta (solo tras respaldo nuevo verificado, o simulación -WhatIf)
    if (-not $backupVerified -and -not $WhatIfPreference) {
        throw "Barrera de seguridad: no se confirmó un respaldo nuevo verificado; se omite la política de retención y se conservan todas las copias anteriores."
    }

    $deletedCount = 0
    if (Test-Path -LiteralPath $BackupDirectory) {
        Write-Host "`n[Paso 2] Evaluando política de retención en '$BackupDirectory'..." -ForegroundColor Yellow
        if ($WhatIfPreference -and -not $backupVerified) {
            Write-Host "  [WhatIf] En ejecución real esta fase solo se ejecuta después de confirmar BACKUP DATABASE + RESTORE VERIFYONLY." -ForegroundColor Gray
        }

        $cutoffDate = (Get-Date).AddDays(-$RetentionDays)
        $oldBackups = @(Get-ChildItem -LiteralPath $BackupDirectory -Filter "${DatabaseName}_Full_*.bak" -File |
            Where-Object {
                $_.LastWriteTime -lt $cutoffDate -and
                (-not $createdBackupPath -or -not $_.FullName.Equals($createdBackupPath, [System.StringComparison]::OrdinalIgnoreCase))
            })

        if ($oldBackups.Count -gt 0) {
            foreach ($oldFile in $oldBackups) {
                if ($PSCmdlet.ShouldProcess($oldFile.FullName, "Eliminar respaldo obsoleto (antigüedad > $RetentionDays días)")) {
                    Remove-Item -LiteralPath $oldFile.FullName -Force
                    $deletedCount++
                    Write-Host "  [ELIMINADO] $($oldFile.Name) (Fecha: $($oldFile.LastWriteTime))" -ForegroundColor DarkGray
                }
            }
        } else {
            Write-Host "  No se encontraron archivos de respaldo que superen los $RetentionDays días de antigüedad." -ForegroundColor White
        }
    } else {
        Write-Host "`n[Paso 2] El directorio de respaldo '$BackupDirectory' no existe físicamente en disco; se omite evaluación de retención." -ForegroundColor Gray
    }

    if ($backupVerified -and -not $WhatIfPreference) {
        $elapsedSec = [math]::Round($backupStopwatch.Elapsed.TotalSeconds, 2)
        $okMsg = "Respaldo verificado de $DatabaseName ($ServerInstance) completado en ${elapsedSec}s. Archivo: $createdBackupPath ($createdBackupBytes bytes). Copias obsoletas depuradas: $deletedCount."
        Write-BackupLog -Level "INFO" -Message $okMsg
        Write-BackupEventLog -EntryType "Information" -EventId $script:EventIdSuccess -Message $okMsg
    }

    Write-Host "`nOperación de gestión de respaldo completada." -ForegroundColor Cyan
} catch {
    $failureDetail = $_.Exception.Message
    Write-Host "`n[ERROR CRÍTICO] La tarea de respaldo falló: $failureDetail" -ForegroundColor Red
    Write-Host "  Las copias de respaldo anteriores se conservaron sin cambios." -ForegroundColor Yellow
    Send-BackupFailureAlert -FailureMessage $failureDetail
    throw
}
