<#
.SYNOPSIS
    Instala, actualiza, revierte, recupera o diagnostica Sistema Gimnasio en un puesto Windows a partir del paquete versionado (Issue #14).
.DESCRIPTION
    Estructura en el puesto (InstallRoot, con ACL NTFS restringida: solo SYSTEM y Administradores escriben; usuarios lectura/ejecución):
      app\              versión activa (accesos directos apuntan a app\Sistema_Gimnasio.exe)
      app.anterior\     versión previa conservada para -Rollback (un nivel)
      estado\instalacion.json   versión activa/previa, arquitectura, respaldo previo a migración, operación en curso e historial
      estado\registro-puesto-<fecha>.json  registro del puesto: versión, arquitectura, driver/lector, compatibilidad y diagnóstico
      logs\             transcripción de cada ejecución
      staging\          extracción temporal del paquete (solo SYSTEM y Administradores; se limpia)

    Instalación nueva:   verifica .sha256 del ZIP y el manifiesto (-Force), asegura ACL en InstallRoot, valida prerrequisitos y
                         SDK exacto (versión y SHA-256), prepara archivos antes de tocar SQL, crea la base solo con -InitializeDatabase,
                         aplica migraciones idempotentes, configura privilegios mínimos (-AppSqlUser), activa app y diagnostica.
    Actualización:       valida que la cadena de la app y las migraciones apunten a la misma instancia/base, conserva connectionStrings
                         (incluso cifradas con configProtectionProvider) y valida el SDK antes de tocar SQL; respalda con
                         Backup-Database.ps1 (-RequireRestrictedAcl -AllowedAclPrincipals -SkipRetention), registra operación en curso
                         y metadatos RESTORE HEADERONLY antes de migrar; si falla la migración o la activación, compensa base y carpetas.
    -Rollback:           exige registro de respaldo previo de la versión activa (salvo -SkipDatabase explícito), verifica existencia,
                         SHA-256, RESTORE HEADERONLY/VERIFYONLY e identidad de instancia/base ANTES de actuar, prepara archivos,
                         toma respaldo de seguridad sin retención (-SkipRetention), lo persiste junto a operacionEnCurso ANTES de restaurar
                         y compensa si falla la activación.
    -RecoverOnly:        detecta una operación interrumpida (operacionEnCurso, p. ej. SINGLE_USER o RESTORING), recupera carpetas,
                         re-restaura el respaldo registrado y devuelve la base a MULTI_USER.
    -DiagnoseOnly:       solo verificación inicial / diagnóstico del puesto instalado (informa ERROR si hay operación pendiente).

    Requiere ejecutarse con una cuenta administradora del puesto y con permisos de instalación en SQL Server
    (crear base, migrar, respaldar y restaurar). La aplicación NUNCA debe operar con esa cuenta: use rl_GymAppRuntime.
.PARAMETER PackagePath
    Paquete .zip o directorio extraído. Por defecto, el paquete que contiene este script.
.PARAMETER InstallRoot
    Carpeta de instalación (por defecto "$env:ProgramFiles\SistemaGimnasio").
.PARAMETER ConfigFile
    Plantilla de entorno .psd1 (config\entorno-*.psd1). Los parámetros explícitos tienen prioridad.
.PARAMETER ServerInstance
    Instancia SQL Server (por defecto .\SQLEXPRESS01).
.PARAMETER BackupDirectory
    Carpeta para el respaldo previo a la migración (en modo red DEBE ser una ruta UNC compartida).
.PARAMETER BackupAllowedPrincipals
    Cuentas de servicio adicionales autorizadas en la ACL de -BackupDirectory (pasadas a -AllowedAclPrincipals de Backup-Database.ps1).
.PARAMETER InitializeDatabase
    Permite crear la base desde database\SistemaGimnasio.sql si no existe (si no, falla cerrada).
.PARAMETER DataDirectory
    Carpeta opcional donde colocar los archivos físicos (.mdf/.ldf) al crear una base nueva con -InitializeDatabase.
    Si se omite, SQL Server usa su carpeta de datos predeterminada.
.PARAMETER AppSqlUser
    Login SQL (o Windows) ya existente al que aplicar scripts\Configure-SqlLeastPrivilege.sql (rol rl_GymAppRuntime).
.PARAMETER VendorSdkPath
    Carpeta del SDK/RTE DigitalPersona obtenido por el canal oficial donde buscar las 4 DLL requeridas.
.PARAMETER AllowMissingVendorSdk
    Permite terminar la instalación sin las DLL del fabricante (el diagnóstico lo registra como ERROR).
    Si alguna DLL está presente pero no coincide con el manifiesto, falla cerrada igualmente.
.PARAMETER SkipDatabase
    No toca la base de datos (ni migraciones ni restauración).
.PARAMETER SqlcmdPath
    Ruta explícita a sqlcmd.exe.
.PARAMETER Rollback
    Revierte la aplicación y la base a la versión previa conservada.
.PARAMETER RecoverOnly
    Ejecuta únicamente la recuperación automática de una operación interrumpida pendiente (operacionEnCurso).
.PARAMETER DiagnoseOnly
    Solo verificación inicial / diagnóstico del puesto instalado.
.PARAMETER Force
    Reinstala aunque la versión del paquete coincida con la activa.
#>
[CmdletBinding()]
param(
    [string]$PackagePath = "",
    [string]$InstallRoot = "",
    [string]$ConfigFile = "",
    [string]$ServerInstance = "",
    [string]$BackupDirectory = "",
    [string[]]$BackupAllowedPrincipals = @(),
    [switch]$InitializeDatabase,
    [string]$DataDirectory = "",
    [string]$AppSqlUser = "",
    [string]$VendorSdkPath = "",
    [switch]$AllowMissingVendorSdk,
    [switch]$SkipDatabase,
    [string]$SqlcmdPath = "",
    [switch]$Rollback,
    [switch]$RecoverOnly,
    [switch]$DiagnoseOnly,
    [switch]$Force
)

$ErrorActionPreference = "Stop"
Import-Module (Join-Path $PSScriptRoot "GymPackage.Common.psm1") -Force

$script:DatabaseName = Get-GymDatabaseName
$script:ExitCode = 0
$script:TranscriptStarted = $false

function Write-Step([string]$Message) { Write-Host "`n==> $Message" -ForegroundColor Cyan }

function Move-GymDirectoryAtomic([string]$Source, [string]$Destination) {
    # Usa [System.IO.Directory]::Move (Win32 MoveFileW) en lugar de Move-Item: en NTFS dentro del mismo
    # volumen es atómico y nunca cae en copia+borrado parcial archivo a archivo si hay un archivo bloqueado.
    [System.IO.Directory]::Move($Source, $Destination)
}

function Save-JsonFile([string]$Path, $Object) {
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, ($Object | ConvertTo-Json -Depth 14), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function ConvertTo-OrderedMap($Object) {
    if ($null -eq $Object) { return $null }
    if ($Object -is [string] -or $Object -is [ValueType]) { return $Object }
    if ($Object -is [System.Collections.IDictionary]) {
        $h = [ordered]@{}
        foreach ($k in $Object.Keys) { $h[$k] = ConvertTo-OrderedMap $Object[$k] }
        return $h
    }
    if ($Object -is [System.Collections.IEnumerable]) {
        $list = @()
        foreach ($item in $Object) { $list += ,(ConvertTo-OrderedMap $item) }
        return ,$list
    }
    $h = [ordered]@{}
    foreach ($p in $Object.PSObject.Properties) { $h[$p.Name] = ConvertTo-OrderedMap $p.Value }
    return $h
}

function Get-InstallState([string]$StatePath) {
    if (-not (Test-Path -LiteralPath $StatePath -PathType Leaf)) {
        $empty = [ordered]@{}
        $empty["formatoEstado"] = 1
        $empty["actual"] = $null
        $empty["anterior"] = $null
        $empty["respaldoPrevioMigracion"] = $null
        $empty["ultimoRespaldoSeguridadReversion"] = $null
        $empty["operacionEnCurso"] = $null
        $empty["historial"] = @()
        return $empty
    }
    $raw = Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
    $st = [ordered]@{}
    $st["formatoEstado"] = 1
    $st["actual"] = ConvertTo-OrderedMap $raw.actual
    $st["anterior"] = ConvertTo-OrderedMap $raw.anterior
    $st["respaldoPrevioMigracion"] = ConvertTo-OrderedMap $raw.respaldoPrevioMigracion
    $st["ultimoRespaldoSeguridadReversion"] = ConvertTo-OrderedMap $raw.ultimoRespaldoSeguridadReversion
    $hasOp = ($raw.PSObject.Properties.Name -contains "operacionEnCurso")
    $st["operacionEnCurso"] = if ($hasOp) { ConvertTo-OrderedMap $raw.operacionEnCurso } else { $null }
    $st["historial"] = @($raw.historial | ForEach-Object { ConvertTo-OrderedMap $_ })
    return $st
}

function Add-History($State, [string]$Action, [string]$Version, [string]$Result, [string]$Detail = "") {
    $entry = [ordered]@{}
    $entry["accion"] = $Action
    $entry["version"] = $Version
    $entry["resultado"] = $Result
    $entry["detalle"] = $Detail
    $entry["fechaUtc"] = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    $entry["usuario"] = "$env:USERDOMAIN\$env:USERNAME"
    $entry["equipo"] = $env:COMPUTERNAME
    $State.historial = @($State.historial) + @($entry)
}

function Resolve-BackupAllowedPrincipals($SqlInfo, [bool]$IsRemote) {
    $principals = New-Object System.Collections.Generic.List[string]
    foreach ($entry in @($BackupAllowedPrincipals)) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        foreach ($part in ($entry -split ';')) {
            if (-not [string]::IsNullOrWhiteSpace($part)) {
                $trimmed = $part.Trim()
                if (-not $principals.Contains($trimmed)) { $principals.Add($trimmed) }
            }
        }
    }
    if ($principals.Count -eq 0) {
        if ($ServerInstance -match '^(?i)\(localdb\)\\') {
            $currentSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            $principals.Add($currentSid)
        } elseif ($null -ne $SqlInfo -and -not [string]::IsNullOrWhiteSpace($SqlInfo.ServiceAccount)) {
            try {
                [void](ConvertTo-GymSid -Account $SqlInfo.ServiceAccount)
                $principals.Add($SqlInfo.ServiceAccount)
            } catch {
                if ($IsRemote) {
                    throw "En modo red, indique -BackupAllowedPrincipals (o BackupAllowedPrincipals en -ConfigFile) con la cuenta autorizada del servicio SQL para validar la ACL del recurso compartido '$BackupDirectory'."
                }
                throw "No se pudo resolver la cuenta del servicio SQL '$($SqlInfo.ServiceAccount)' para -AllowedAclPrincipals: $($_.Exception.Message)"
            }
        } elseif ($IsRemote) {
            throw "En modo red, indique -BackupAllowedPrincipals (o BackupAllowedPrincipals en -ConfigFile) para validar la ACL restringida del recurso compartido '$BackupDirectory'."
        } else {
            $principals.Add("S-1-5-18")
        }
    }
    return ,@($principals.ToArray())
}

function Assert-BackupDirectoryReady($SqlInfo, [string]$Reason, [switch]$CheckSharedAccess) {
    if ([string]::IsNullOrWhiteSpace($BackupDirectory)) {
        throw "Se requiere -BackupDirectory (o BackupDirectory en -ConfigFile) para respaldar [$($script:DatabaseName)] antes de $Reason. Operación cancelada sin cambios."
    }
    $machineName = if ($null -ne $SqlInfo) { [string]$SqlInfo.MachineName } else { "" }
    $isRemote = Test-GymIsRemoteSqlInstance -ServerInstance $ServerInstance -ServerMachineName $machineName
    if ($isRemote) {
        if (-not (Test-GymUncPath -Path $BackupDirectory)) {
            throw "En modo red (instancia remota '$ServerInstance'), -BackupDirectory debe ser una ruta UNC compartida (\\servidor\recurso\...) accesible por el servicio SQL Server y por este puesto. Ruta local rechazada: '$BackupDirectory'."
        }
        if (-not (Test-Path -LiteralPath $BackupDirectory -PathType Container)) {
            throw "La ruta UNC de respaldos '$BackupDirectory' no existe o no es accesible desde este puesto."
        }
    }
    $allowedPrincipals = Resolve-BackupAllowedPrincipals -SqlInfo $SqlInfo -IsRemote $isRemote
    if (-not $isRemote -and -not (Test-Path -LiteralPath $BackupDirectory)) {
        New-Item -ItemType Directory -Path $BackupDirectory -Force | Out-Null
        Set-GymBackupDirectoryAcl -BackupDirectory $BackupDirectory -AllowedPrincipals $allowedPrincipals
        Write-Host "  [ACL OK] Directorio de respaldos creado con ACL restringida: $BackupDirectory" -ForegroundColor Green
    }
    if ($CheckSharedAccess -and $null -ne $SqlInfo) {
        Confirm-GymSharedBackupDirectory -ServerInstance $ServerInstance -BackupDirectory $BackupDirectory
    }
    return ,@($allowedPrincipals)
}

function Invoke-PreMigrationBackup([string]$Reason, $SqlInfo) {
    $allowedPrincipals = Assert-BackupDirectoryReady -SqlInfo $SqlInfo -Reason $Reason -CheckSharedAccess
    $backupScript = Join-Path $PSScriptRoot "Backup-Database.ps1"
    if (-not (Test-Path -LiteralPath $backupScript)) { throw "No se encontró $backupScript." }
    Write-Host "  Respaldo verificado con scripts\Backup-Database.ps1 ($Reason; -RequireRestrictedAcl -SkipRetention)..."
    $psArgs = @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $backupScript,
        "-ServerInstance", $ServerInstance,
        "-BackupDirectory", $BackupDirectory,
        "-RequireRestrictedAcl",
        "-AllowedAclPrincipals", ($allowedPrincipals -join ";"),
        "-SkipRetention"
    )
    if (-not [string]::IsNullOrWhiteSpace($script:SqlcmdExe)) { $psArgs += @("-SqlcmdPath", $script:SqlcmdExe) }
    $previous = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $out = & powershell.exe @psArgs 2>&1
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $previous }
    $lines = @($out | ForEach-Object { if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ } })
    foreach ($l in $lines) { Write-Host "    $l" }
    if ($code -ne 0) { throw "Backup-Database.ps1 terminó con código $code; no se continúa ($Reason)." }
    $marker = $lines | Where-Object { $_ -match '^\s*BACKUP_FILE=(.+)$' } | Select-Object -Last 1
    $verified = $lines | Where-Object { $_ -match '^\s*BACKUP_VERIFIED=OK\s*$' } | Select-Object -First 1
    if (-not $marker -or -not $verified) { throw "Backup-Database.ps1 no confirmó BACKUP_FILE/BACKUP_VERIFIED=OK; no se continúa ($Reason)." }
    $file = ([regex]::Match($marker, '^\s*BACKUP_FILE=(.+)$')).Groups[1].Value.Trim()
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "El respaldo reportado no existe en disco desde este puesto: $file" }
    $fullFile = (Get-Item -LiteralPath $file).FullName
    Confirm-GymSharedBackupFile -ServerInstance $ServerInstance -BackupFile $fullFile
    $header = Get-GymBackupHeader -ServerInstance $ServerInstance -BackupFile $fullFile
    if (-not $header.DatabaseName.Equals($script:DatabaseName, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "La cabecera RESTORE HEADERONLY del respaldo '$fullFile' declara la base '$($header.DatabaseName)' y no '$($script:DatabaseName)'."
    }
    if ($null -ne $SqlInfo -and -not [string]::IsNullOrWhiteSpace($SqlInfo.ServerName) -and -not $header.ServerName.Equals($SqlInfo.ServerName, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "La cabecera RESTORE HEADERONLY del respaldo '$fullFile' declara ServerName '$($header.ServerName)', distinto de la instancia actual '$($SqlInfo.ServerName)'."
    }
    if ($null -ne $SqlInfo -and -not [string]::IsNullOrWhiteSpace($SqlInfo.FamilyGuid) -and -not [string]::IsNullOrWhiteSpace($header.FamilyGUID) -and ($header.FamilyGUID -ne $SqlInfo.FamilyGuid)) {
        throw "El FamilyGUID del respaldo ($($header.FamilyGUID)) no coincide con la base actual ($($SqlInfo.FamilyGuid))."
    }
    $rec = [ordered]@{}
    $rec["archivo"] = $fullFile
    $rec["sha256"] = Get-GymFileSha256 -Path $fullFile
    $rec["fechaUtc"] = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    $rec["motivo"] = $Reason
    $rec["servidorInstancia"] = $ServerInstance
    $rec["serverName"] = $header.ServerName
    $rec["databaseName"] = $header.DatabaseName
    $rec["bindingId"] = $header.BindingID
    $rec["familyGuid"] = $header.FamilyGUID
    $rec["backupSetGuid"] = $header.BackupSetGUID
    return $rec
}

function Assert-BackupMatchesTarget($Backup, $SqlInfo, [switch]$AllowNonOnlineTarget) {
    if ($null -eq $Backup) { throw "No hay registro de respaldo para restaurar." }
    $file = [string]$Backup.archivo
    if ([string]::IsNullOrWhiteSpace($file) -or -not (Test-Path -LiteralPath $file -PathType Leaf)) {
        throw "No existe el archivo de respaldo requerido: '$file'."
    }
    $recordedSha = ([string]$Backup.sha256).ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($recordedSha)) {
        throw "El registro del respaldo '$file' no contiene SHA-256; restauración cancelada."
    }
    $actualSha = Get-GymFileSha256 -Path $file
    if ($actualSha -ne $recordedSha) {
        throw "El SHA-256 del respaldo '$file' no coincide con el registrado (esperado: $recordedSha; real: $actualSha); restauración cancelada."
    }
    $recServer = [string]$Backup.serverName
    $recDb = [string]$Backup.databaseName
    $recFamily = ([string]$Backup.familyGuid).ToLowerInvariant()
    $recBinding = ([string]$Backup.bindingId).ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($recServer) -or [string]::IsNullOrWhiteSpace($recDb) -or ([string]::IsNullOrWhiteSpace($recFamily) -and [string]::IsNullOrWhiteSpace($recBinding))) {
        throw "El registro del respaldo '$file' no vincula instancia/base/identidad (serverName, databaseName, familyGuid/bindingId); restauración rechazada."
    }
    if (-not $recDb.Equals($script:DatabaseName, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "El respaldo registrado pertenece a la base '$recDb' y no a '$($script:DatabaseName)'; restauración rechazada."
    }
    if (-not $SqlInfo.ServerName.Equals($recServer, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "La instancia destino '$($SqlInfo.ServerName)' no coincide con la instancia registrada del respaldo ('$recServer'); restauración rechazada."
    }
    Confirm-GymSharedBackupFile -ServerInstance $ServerInstance -BackupFile $file
    $header = Get-GymBackupHeader -ServerInstance $ServerInstance -BackupFile $file
    if (-not $header.DatabaseName.Equals($script:DatabaseName, [System.StringComparison]::OrdinalIgnoreCase) -or -not $header.DatabaseName.Equals($recDb, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "RESTORE HEADERONLY indica base '$($header.DatabaseName)' (se esperaba '$recDb'); restauración rechazada."
    }
    if (-not $header.ServerName.Equals($recServer, [System.StringComparison]::OrdinalIgnoreCase) -or -not $header.ServerName.Equals($SqlInfo.ServerName, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "RESTORE HEADERONLY indica instancia '$($header.ServerName)', distinta de '$($SqlInfo.ServerName)'; restauración rechazada."
    }
    if (-not [string]::IsNullOrWhiteSpace($recFamily) -and $header.FamilyGUID -ne $recFamily) {
        throw "RESTORE HEADERONLY indica FamilyGUID '$($header.FamilyGUID)' distinto del registrado '$recFamily'; restauración rechazada."
    }
    if (-not [string]::IsNullOrWhiteSpace($recBinding) -and $header.BindingID -ne $recBinding) {
        throw "RESTORE HEADERONLY indica BindingID '$($header.BindingID)' distinto del registrado '$recBinding'; restauración rechazada."
    }
    if (-not $AllowNonOnlineTarget -and $SqlInfo.DatabaseExists -and $SqlInfo.DatabaseStatus.Equals("ONLINE", [System.StringComparison]::OrdinalIgnoreCase)) {
        if (-not [string]::IsNullOrWhiteSpace($SqlInfo.FamilyGuid) -and -not [string]::IsNullOrWhiteSpace($recFamily) -and $SqlInfo.FamilyGuid -ne $recFamily) {
            throw "La base destino [$($script:DatabaseName)] en '$($SqlInfo.ServerName)' tiene FamilyGUID '$($SqlInfo.FamilyGuid)', distinto del respaldo '$recFamily' (es otra base); restauración rechazada."
        }
    }
}

function Test-BackupVerifyOnly([string]$BackupFile) {
    $verifySql = Join-Path $script:WorkDir ("verificar-" + [Guid]::NewGuid().ToString("N").Substring(0, 8) + ".sql")
    $sql = @'
SET NOCOUNT ON;
DECLARE @Archivo NVARCHAR(4000) = N'$(BackupFile)';
RESTORE VERIFYONLY FROM DISK = @Archivo WITH CHECKSUM;
PRINT N'VERIFY_DONE=OK';
'@
    [System.IO.File]::WriteAllText($verifySql, $sql, (New-Object System.Text.UTF8Encoding($true)))
    try {
        $lines = Invoke-GymSqlcmd -SqlcmdExe $script:SqlcmdExe -ServerInstance $ServerInstance -Database "master" -InputFile $verifySql -Variables @("BackupFile=`"$BackupFile`"") -Description "Verificación previa (RESTORE VERIFYONLY) de $BackupFile"
        if (-not ($lines | Where-Object { $_ -match '^\s*VERIFY_DONE=OK\s*$' })) { throw "RESTORE VERIFYONLY no confirmó VERIFY_DONE=OK." }
    } finally {
        Remove-Item -LiteralPath $verifySql -Force -ErrorAction SilentlyContinue
    }
}

function Restore-DatabaseFromBackup($Backup, [switch]$AllowNonOnlineTarget) {
    $sqlInfo = Get-GymSqlInstanceInfo -ServerInstance $ServerInstance -Database $script:DatabaseName
    Assert-BackupMatchesTarget -Backup $Backup -SqlInfo $sqlInfo -AllowNonOnlineTarget:$AllowNonOnlineTarget
    $file = [string]$Backup.archivo
    $restoreSql = Join-Path $script:WorkDir ("restaurar-" + [Guid]::NewGuid().ToString("N").Substring(0, 8) + ".sql")
    $sql = @'
SET NOCOUNT ON;
SET XACT_ABORT ON;
DECLARE @Archivo NVARCHAR(4000) = N'$(BackupFile)';
RESTORE VERIFYONLY FROM DISK = @Archivo WITH CHECKSUM;
BEGIN TRY
    IF DB_ID(N'SistemaGimnasio') IS NOT NULL
    BEGIN
        DECLARE @killSql NVARCHAR(MAX) = N'';
        SELECT @killSql = @killSql + N'KILL ' + CAST(session_id AS NVARCHAR(12)) + N';'
        FROM sys.dm_exec_sessions
        WHERE database_id = DB_ID(N'SistemaGimnasio') AND session_id <> @@SPID;
        IF LEN(@killSql) > 0
            EXEC sp_executesql @killSql;

        DECLARE @dbStatus NVARCHAR(64) = CAST(DATABASEPROPERTYEX(N'SistemaGimnasio', 'Status') AS NVARCHAR(64));
        IF @dbStatus = N'ONLINE'
        BEGIN
            ALTER DATABASE [SistemaGimnasio] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
        END
        ELSE IF @dbStatus NOT IN (N'RESTORING', N'RECOVERING')
        BEGIN
            ALTER DATABASE [SistemaGimnasio] SET OFFLINE WITH ROLLBACK IMMEDIATE;
        END
    END;
    RESTORE DATABASE [SistemaGimnasio] FROM DISK = @Archivo WITH REPLACE, CHECKSUM, RECOVERY;
    ALTER DATABASE [SistemaGimnasio] SET MULTI_USER;
    IF CAST(DATABASEPROPERTYEX(N'SistemaGimnasio', 'Status') AS NVARCHAR(64)) <> N'ONLINE'
       OR CAST(DATABASEPROPERTYEX(N'SistemaGimnasio', 'UserAccess') AS NVARCHAR(64)) <> N'MULTI_USER'
    BEGIN
        RAISERROR(N'La base [SistemaGimnasio] no quedó ONLINE y MULTI_USER tras restaurar.', 16, 1);
    END;
    PRINT N'RESTORE_DONE=OK';
END TRY
BEGIN CATCH
    IF DB_ID(N'SistemaGimnasio') IS NOT NULL
       AND CAST(DATABASEPROPERTYEX(N'SistemaGimnasio', 'Status') AS NVARCHAR(64)) = N'ONLINE'
       AND CAST(DATABASEPROPERTYEX(N'SistemaGimnasio', 'UserAccess') AS NVARCHAR(64)) = N'SINGLE_USER'
    BEGIN
        BEGIN TRY
            ALTER DATABASE [SistemaGimnasio] SET MULTI_USER;
        END TRY
        BEGIN CATCH
            -- conservar el error original
        END CATCH;
    END;
    THROW;
END CATCH;
'@
    [System.IO.File]::WriteAllText($restoreSql, $sql, (New-Object System.Text.UTF8Encoding($true)))
    try {
        $lines = Invoke-GymSqlcmd -SqlcmdExe $script:SqlcmdExe -ServerInstance $ServerInstance -Database "master" -InputFile $restoreSql -Variables @("BackupFile=`"$file`"") -Description "Restauración de [$($script:DatabaseName)]"
        if (-not ($lines | Where-Object { $_ -match '^\s*RESTORE_DONE=OK\s*$' })) { throw "La restauración no confirmó RESTORE_DONE=OK." }
        Write-Host "  [OK] Base [$($script:DatabaseName)] restaurada (ONLINE/MULTI_USER) desde $file" -ForegroundColor Green
    } finally {
        Remove-Item -LiteralPath $restoreSql -Force -ErrorAction SilentlyContinue
    }
}

function Assert-AppConnectionMatchesTarget([string]$AppDir, $SqlInfo) {
    foreach ($cfgName in @("Sistema_Gimnasio.exe.config", "BiometricApp.exe.config")) {
        $cfgPath = Join-Path $AppDir $cfgName
        if (-not (Test-Path -LiteralPath $cfgPath -PathType Leaf)) {
            if ($cfgName -ieq "Sistema_Gimnasio.exe.config") {
                throw "No existe $cfgPath en la instalación activa; no se puede verificar la alineación de instancia/base."
            }
            continue
        }
        $eff = Get-GymEffectiveConnectionString -ConfigPath $cfgPath
        if ($eff.IsEncrypted -and -not $eff.DecryptionSucceeded) {
            throw "La sección connectionStrings de '$cfgName' está cifrada ($($eff.ProtectionProvider)) y no se pudo descifrar en este contexto para verificar que apunta a la misma instancia/base ($($eff.ErrorMessage))."
        }
        if (-not $eff.Exists -or [string]::IsNullOrWhiteSpace($eff.ConnectionString)) {
            throw "No existe la cadena GymDbConnection en '$cfgPath'; actualización cancelada sin cambios."
        }
        $builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($eff.ConnectionString)
        $cfgDb = [string]$builder.InitialCatalog
        if ([string]::IsNullOrWhiteSpace($cfgDb) -or -not $cfgDb.Equals($script:DatabaseName, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "La cadena GymDbConnection en '$cfgName' apunta a la base '$cfgDb', distinta de '$($script:DatabaseName)'. Actualización cancelada sin cambios."
        }
        try {
            $appTarget = Get-GymSqlTargetFromConnectionString -ConnectionString $eff.ConnectionString
        } catch {
            throw "No se pudo conectar con GymDbConnection de '$cfgName' para verificar que coincide con la instancia objetivo '$ServerInstance': $($_.Exception.Message)"
        }
        if (-not $appTarget.DatabaseName.Equals($script:DatabaseName, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "La cadena GymDbConnection de '$cfgName' se conectó a la base '$($appTarget.DatabaseName)' y no a '$($script:DatabaseName)'. Actualización cancelada sin cambios."
        }
        if (-not $appTarget.ServerName.Equals($SqlInfo.ServerName, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "La cadena GymDbConnection de '$cfgName' apunta a la instancia '$($appTarget.ServerName)', distinta de la instancia de migración '$($SqlInfo.ServerName)'. Actualización cancelada sin cambios."
        }
        if (-not [string]::IsNullOrWhiteSpace($appTarget.FamilyGuid) -and -not [string]::IsNullOrWhiteSpace($SqlInfo.FamilyGuid) -and ($appTarget.FamilyGuid -ne $SqlInfo.FamilyGuid)) {
            throw "La base a la que apunta '$cfgName' (FamilyGUID $($appTarget.FamilyGuid)) difiere de la base objetivo ($($SqlInfo.FamilyGuid)). Actualización cancelada sin cambios."
        }
    }
    Write-Host "  [OK] Cadena GymDbConnection alineada con la instancia [$($SqlInfo.ServerName)] y base [$($script:DatabaseName)]." -ForegroundColor Green
}

function Assert-NoRunningGymProcesses([string]$AppDir) {
    if (-not (Test-Path -LiteralPath $AppDir -PathType Container)) { return }
    $fullApp = [System.IO.Path]::GetFullPath($AppDir).TrimEnd('\') + '\'
    foreach ($procName in @("Sistema_Gimnasio", "BiometricApp")) {
        foreach ($p in @(Get-Process -Name $procName -ErrorAction SilentlyContinue)) {
            $exe = ""
            try { $exe = $p.MainModule.FileName } catch { $exe = "" }
            if (-not [string]::IsNullOrWhiteSpace($exe) -and $exe.StartsWith($fullApp, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "El proceso '$procName' (PID $($p.Id)) se está ejecutando desde '$AppDir'. Cierre la aplicación antes de continuar."
            }
        }
    }
}

function Invoke-Migrations([string]$PackageRoot) {
    $migDir = Join-Path $PackageRoot "database\migrations"
    $applied = @()
    foreach ($m in @(Get-ChildItem -LiteralPath $migDir -Filter "*.sql" -File | Sort-Object Name)) {
        Write-Host "  Aplicando migración $($m.Name)..."
        [void](Invoke-GymSqlcmd -SqlcmdExe $script:SqlcmdExe -ServerInstance $ServerInstance -Database $script:DatabaseName -InputFile $m.FullName -Description "Migración $($m.Name)")
        $applied += $m.Name
    }
    return $applied
}

function Copy-VendorSdk([string]$TargetAppDir, [string[]]$SourceDirs) {
    $copied = @()
    foreach ($name in (Get-GymVendorSdkFileNames)) {
        $target = Join-Path $TargetAppDir $name
        $found = $null
        foreach ($dir in $SourceDirs) {
            if ([string]::IsNullOrWhiteSpace($dir) -or -not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
            $direct = Join-Path $dir $name
            if (Test-Path -LiteralPath $direct -PathType Leaf) { $found = $direct; break }
            $deep = Get-ChildItem -LiteralPath $dir -Recurse -File -Filter $name -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($deep) { $found = $deep.FullName; break }
        }
        if ($found) {
            Copy-Item -LiteralPath $found -Destination $target -Force
            $copied += $name
        }
    }
    return $copied
}

function Preserve-ConnectionStringsFromActiveApp([string]$SourceAppDir, [string]$TargetAppDir) {
    $mainSrc = Join-Path $SourceAppDir "Sistema_Gimnasio.exe.config"
    $mainSec = Get-GymConnectionStringsSection -ConfigPath $mainSrc
    $mainDst = Join-Path $TargetAppDir "Sistema_Gimnasio.exe.config"
    if ($mainSec.Exists -and ($mainSec.IsEncrypted -or $mainSec.ConnectionStrings.Count -gt 0)) {
        if (Test-Path -LiteralPath $mainDst -PathType Leaf) {
            Set-GymConnectionStringsSection -ConfigPath $mainDst -SectionInfo $mainSec
        }
        if ($mainSec.IsEncrypted) {
            Write-Host "  Se conserva intacta la sección connectionStrings cifrada ($($mainSec.ProtectionProvider)) de Sistema_Gimnasio.exe.config." -ForegroundColor Green
        } else {
            Write-Host "  Se conserva la configuración de conexión de la versión activa ($($mainSec.ConnectionStrings.Count) cadena(s))."
        }
    }

    $bioSrc = Join-Path $SourceAppDir "BiometricApp.exe.config"
    $bioDst = Join-Path $TargetAppDir "BiometricApp.exe.config"
    if (Test-Path -LiteralPath $bioDst -PathType Leaf) {
        $bioSec = Get-GymConnectionStringsSection -ConfigPath $bioSrc
        if ($bioSec.Exists -and ($bioSec.IsEncrypted -or $bioSec.ConnectionStrings.Count -gt 0)) {
            Set-GymConnectionStringsSection -ConfigPath $bioDst -SectionInfo $bioSec
        } elseif ($mainSec.Exists -and ($mainSec.IsEncrypted -or $mainSec.ConnectionStrings.Count -gt 0)) {
            Set-GymConnectionStringsSection -ConfigPath $bioDst -SectionInfo $mainSec
        }
    }
    return $mainSec
}

function Get-AppFingerprint([string]$AppDir) {
    $sb = New-Object System.Text.StringBuilder
    foreach ($f in (Get-ChildItem -LiteralPath $AppDir -Recurse -File | Sort-Object FullName)) {
        $rel = Get-GymRelativePath -Root $AppDir -FullPath $f.FullName
        if ($rel -match '\.config$') { continue }
        [void]$sb.Append($rel).Append('=').Append((Get-GymFileSha256 -Path $f.FullName)).Append("`n")
    }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($sb.ToString()))
        return ([BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
    } finally { $sha.Dispose() }
}

function Write-PuestoRecord([string]$AppDir, $Manifest, [string]$Action, $State, [string]$InstallRootPath) {
    Write-Step "Verificación inicial y diagnóstico del puesto"
    $diag = Invoke-GymDiagnostics -AppDirectory $AppDir -Manifest $Manifest -SkipDatabase:$SkipDatabase -InstallState $State -InstallRootForAclCheck $InstallRootPath
    $diag["accion"] = $Action
    $diag["rutaInstalacion"] = $AppDir
    $diag["huellaAplicacion"] = Get-AppFingerprint -AppDir $AppDir
    Write-GymDiagnosticsSummary -Diagnostics $diag
    $stamp = (Get-Date).ToUniversalTime().ToString("yyyyMMdd_HHmmss")
    $recordPath = Join-Path $script:StateDir "registro-puesto-$stamp.json"
    Save-JsonFile -Path $recordPath -Object $diag
    Write-Host "  Registro del puesto: $recordPath"
    return $diag
}

function Invoke-PendingOperationRecovery($State, [string]$StatePath, [string]$InstallRootPath, [string]$AppDir, [string]$PreviousDir) {
    $op = $State.operacionEnCurso
    if ($null -eq $op) { return $false }

    Write-Step "Recuperación automática de operación interrumpida"
    Write-Host "  Detectada operación pendiente: tipo=$($op.tipo), fase=$($op.fase), iniciada=$($op.iniciadaUtc)" -ForegroundColor Yellow

    # 1. Recuperar carpetas si el intercambio quedó a medias
    $revertedDir = if ($op.Contains("carpetaRevertida")) { [string]$op.carpetaRevertida } else { "" }
    $prevSavedDir = if ($op.Contains("carpetaRespaldoAnterior")) { [string]$op.carpetaRespaldoAnterior } else { "" }
    if (-not (Test-Path -LiteralPath $AppDir -PathType Container)) {
        if (-not [string]::IsNullOrWhiteSpace($revertedDir) -and (Test-Path -LiteralPath $revertedDir -PathType Container)) {
            Move-GymDirectoryAtomic $revertedDir $AppDir
            Write-Host "  [OK] Carpeta app restaurada desde $revertedDir" -ForegroundColor Green
        } elseif (($op.tipo -in @("actualizacion", "instalacion")) -and (Test-Path -LiteralPath $PreviousDir -PathType Container)) {
            Move-GymDirectoryAtomic $PreviousDir $AppDir
            Write-Host "  [OK] Carpeta app restaurada desde $PreviousDir" -ForegroundColor Green
        }
    }
    if (-not (Test-Path -LiteralPath $PreviousDir -PathType Container) -and -not [string]::IsNullOrWhiteSpace($prevSavedDir) -and (Test-Path -LiteralPath $prevSavedDir -PathType Container)) {
        Move-GymDirectoryAtomic $prevSavedDir $PreviousDir
        Write-Host "  [OK] Carpeta app.anterior restaurada desde $prevSavedDir" -ForegroundColor Green
    }
    foreach ($tmpDir in @((Join-Path $InstallRootPath "app.nueva"), (Join-Path $InstallRootPath "app.restaurando"), $prevSavedDir, $revertedDir)) {
        if (-not [string]::IsNullOrWhiteSpace($tmpDir) -and (Test-Path -LiteralPath $tmpDir -PathType Container)) {
            Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # 2. Recuperar base de datos (re-restaurar respaldo registrado y volver a MULTI_USER)
    $recBackup = if ($op.Contains("respaldoRecuperacion")) { $op.respaldoRecuperacion } else { $null }
    if (-not $SkipDatabase -and $null -ne $recBackup) {
        Write-Host "  Re-restaurando base [$($script:DatabaseName)] desde el respaldo registrado de recuperación ($($recBackup.archivo))..." -ForegroundColor Yellow
        Restore-DatabaseFromBackup -Backup $recBackup -AllowNonOnlineTarget
    } elseif (-not $SkipDatabase) {
        # Aunque no hubiera respaldo registrado, asegurar que la base no quede en SINGLE_USER
        $sqlInfo = Get-GymSqlInstanceInfo -ServerInstance $ServerInstance -Database $script:DatabaseName
        if ($sqlInfo.DatabaseExists -and $sqlInfo.DatabaseStatus.Equals("ONLINE", [System.StringComparison]::OrdinalIgnoreCase) -and $sqlInfo.UserAccess.Equals("SINGLE_USER", [System.StringComparison]::OrdinalIgnoreCase)) {
            [void](Invoke-GymSqlcmd -SqlcmdExe $script:SqlcmdExe -ServerInstance $ServerInstance -Database "master" -Query "ALTER DATABASE [$($script:DatabaseName)] SET MULTI_USER;" -Description "Devolver base a MULTI_USER")
            Write-Host "  [OK] Base [$($script:DatabaseName)] devuelta a MULTI_USER." -ForegroundColor Green
        }
    }

    # 3. Restaurar metadatos previos coherentes y limpiar operacionEnCurso
    if ($op.tipo -in @("actualizacion", "instalacion") -and $op.Contains("respaldoPrevioOriginal")) {
        $State.respaldoPrevioMigracion = $op.respaldoPrevioOriginal
    }
    $verLabel = if ($op.Contains("desdeVersion") -and -not [string]::IsNullOrWhiteSpace([string]$op.desdeVersion)) { [string]$op.desdeVersion } elseif ($null -ne $State.actual) { [string]$State.actual.version } else { "" }
    $detail = "Recuperada operación interrumpida ($($op.tipo)/$($op.fase)); base re-restaurada y en MULTI_USER."
    $State.operacionEnCurso = $null
    Add-History $State "recuperacion" $verLabel "OK" $detail
    Save-JsonFile -Path $StatePath -Object $State

    if (Test-Path -LiteralPath $AppDir -PathType Container) {
        [void](Set-GymInstallRootAcl -InstallRoot $InstallRootPath -ResetSubPathOnly $AppDir)
    }
    Write-Host "  [OK] Recuperación completada; estado coherente en versión '$verLabel'." -ForegroundColor Green
    return $true
}

# =====================================================================
function Invoke-GymInstallMain {
    # --- Parámetros desde plantilla de entorno (los explícitos tienen prioridad) ---
    $envConfig = @{}
    if (-not [string]::IsNullOrWhiteSpace($ConfigFile)) {
        $envConfig = Import-PowerShellDataFile -LiteralPath $ConfigFile
        foreach ($k in @($envConfig.Keys)) {
            if ($k -match '(?i)pass|pwd|secret|token') { throw "La plantilla de entorno no debe contener secretos (clave '$k')." }
        }
    }
    function Resolve-Setting([string]$Explicit, [string]$Key, [string]$Default) {
        if (-not [string]::IsNullOrWhiteSpace($Explicit)) { return $Explicit }
        if ($envConfig.ContainsKey($Key) -and -not [string]::IsNullOrWhiteSpace([string]$envConfig[$Key])) { return [string]$envConfig[$Key] }
        return $Default
    }
    $InstallRoot = Resolve-Setting $InstallRoot "InstallRoot" (Join-Path $env:ProgramFiles "SistemaGimnasio")
    $ServerInstance = Resolve-Setting $ServerInstance "ServerInstance" ".\SQLEXPRESS01"
    $BackupDirectory = Resolve-Setting $BackupDirectory "BackupDirectory" ""
    $AppSqlUser = Resolve-Setting $AppSqlUser "AppSqlUser" ""
    $VendorSdkPath = Resolve-Setting $VendorSdkPath "VendorSdkPath" ""
    if (@($BackupAllowedPrincipals).Count -eq 0 -and $envConfig.ContainsKey("BackupAllowedPrincipals")) {
        $cfgPrincipals = $envConfig["BackupAllowedPrincipals"]
        if ($cfgPrincipals -is [string] -and -not [string]::IsNullOrWhiteSpace($cfgPrincipals)) {
            $BackupAllowedPrincipals = @($cfgPrincipals)
        } elseif ($cfgPrincipals -is [System.Collections.IEnumerable]) {
            $BackupAllowedPrincipals = @($cfgPrincipals | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        }
    }

    if (-not (Test-Path -LiteralPath $InstallRoot)) {
        if ($DiagnoseOnly) { throw "No existe la carpeta de instalación '$InstallRoot'." }
        New-Item -ItemType Directory -Path $InstallRoot -Force | Out-Null
    }
    $InstallRoot = (Resolve-Path -LiteralPath $InstallRoot).Path
    $appDir = Join-Path $InstallRoot "app"
    $previousDir = Join-Path $InstallRoot "app.anterior"
    $script:StateDir = Join-Path $InstallRoot "estado"
    $statePath = Join-Path $script:StateDir "instalacion.json"
    $logsDir = Join-Path $InstallRoot "logs"
    $script:WorkDir = Join-Path $InstallRoot "staging"
    if (-not $DiagnoseOnly) {
        foreach ($d in @($script:StateDir, $logsDir, $script:WorkDir)) { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null } }
        # Asegurar ACL NTFS restringida en InstallRoot (app, estado, logs, staging) antes de operar. Falla cerrada si no se puede asegurar.
        $aclCheck = Test-GymInstallRootAcl -InstallRoot $InstallRoot
        if (-not $aclCheck.Compliant) {
            [void](Set-GymInstallRootAcl -InstallRoot $InstallRoot)
            Write-Host "  [ACL OK] ACL restringida aplicada y verificada en $InstallRoot (SYSTEM/Administradores escriben; usuarios solo lectura/ejecución)." -ForegroundColor Green
        }
    }

    $stamp = (Get-Date).ToUniversalTime().ToString("yyyyMMdd_HHmmss")
    if (Test-Path -LiteralPath $logsDir -PathType Container) {
        try { Start-Transcript -LiteralPath (Join-Path $logsDir "install-$stamp.log") -Append | Out-Null; $script:TranscriptStarted = $true } catch { $script:TranscriptStarted = $false }
    }

    $state = Get-InstallState -StatePath $statePath
    $script:SqlcmdExe = $null
    if (-not $SkipDatabase -and -not $DiagnoseOnly) {
        $script:SqlcmdExe = Find-GymSqlcmd -SqlcmdPath $SqlcmdPath
        if (-not $script:SqlcmdExe) { throw "No se encontró sqlcmd.exe. Instale las herramientas de línea de comandos de SQL Server o indique -SqlcmdPath." }
    }

    # ================= DIAGNÓSTICO =================
    if ($DiagnoseOnly) {
        if (-not (Test-Path -LiteralPath $appDir)) { throw "No hay instalación activa en $appDir." }
        $manifest = $null
        $installedManifest = Join-Path $script:StateDir "manifest-actual.json"
        if (Test-Path -LiteralPath $installedManifest) { $manifest = Get-Content -LiteralPath $installedManifest -Raw -Encoding UTF8 | ConvertFrom-Json }
        $diag = Write-PuestoRecord -AppDir $appDir -Manifest $manifest -Action "diagnostico" -State $state -InstallRootPath $InstallRoot
        if ($diag.errores -gt 0) { $script:ExitCode = 2 }
        return
    }

    # ================= RECUPERACIÓN AUTOMÁTICA DE OPERACIÓN INTERRUMPIDA =================
    if ($null -ne $state.operacionEnCurso) {
        [void](Invoke-PendingOperationRecovery -State $state -StatePath $statePath -InstallRootPath $InstallRoot -AppDir $appDir -PreviousDir $previousDir)
        $state = Get-InstallState -StatePath $statePath
        if ($RecoverOnly) {
            if (Test-Path -LiteralPath $appDir -PathType Container) {
                $manifest = $null
                $mPath = Join-Path $script:StateDir "manifest-actual.json"
                if (Test-Path -LiteralPath $mPath) { $manifest = Get-Content -LiteralPath $mPath -Raw -Encoding UTF8 | ConvertFrom-Json }
                $diag = Write-PuestoRecord -AppDir $appDir -Manifest $manifest -Action "recuperacion" -State $state -InstallRootPath $InstallRoot
                if ($diag.errores -gt 0) { $script:ExitCode = 2 }
            }
            return
        }
    } elseif ($RecoverOnly) {
        Write-Host "  No hay operaciones interrumpidas pendientes de recuperación." -ForegroundColor Green
        return
    }

    # ================= REVERSIÓN =================
    if ($Rollback) {
        Write-Step "Reversión a la versión previa conservada"
        if ($null -eq $state.actual -or $null -eq $state.anterior -or -not (Test-Path -LiteralPath $previousDir -PathType Container)) {
            throw "No hay versión previa conservada en $previousDir; no es posible revertir."
        }
        $fromVersion = [string]$state.actual.version
        $toVersion = [string]$state.anterior.version
        Write-Host "  Versión activa: $fromVersion -> se reactivará: $toVersion"

        # 1. Validaciones previas ANTES de tocar SQL o carpetas
        Assert-NoRunningGymProcesses -AppDir $appDir
        $backup = $state.respaldoPrevioMigracion
        $sqlInfo = $null
        if (-not $SkipDatabase) {
            if ($null -eq $backup -or [string]$backup.paraVersion -ne $fromVersion) {
                throw "No hay un respaldo previo a la migración registrado para la versión activa '$fromVersion'. Reversión cancelada sin cambios para evitar desalinear aplicación y base de datos (use -SkipDatabase solo si desea revertir únicamente la aplicación de forma explícita)."
            }
            if ((Test-GymIsRemoteSqlInstance -ServerInstance $ServerInstance) -and -not [string]::IsNullOrWhiteSpace($BackupDirectory) -and -not (Test-GymUncPath -Path $BackupDirectory)) {
                throw "En modo red (instancia remota '$ServerInstance'), -BackupDirectory debe ser una ruta UNC compartida (\\servidor\recurso\...) accesible por el servicio SQL Server y por este puesto. Ruta local rechazada: '$BackupDirectory'."
            }
            # Validar existencia, SHA-256, identidad (RESTORE HEADERONLY), archivo compartido y VERIFYONLY ANTES de tomar respaldo de seguridad
            $sqlInfo = Get-GymSqlInstanceInfo -ServerInstance $ServerInstance -Database $script:DatabaseName
            if (-not $sqlInfo.DatabaseExists) {
                throw "La base [$($script:DatabaseName)] no existe en '$ServerInstance'; reversión cancelada."
            }
            [void](Assert-BackupDirectoryReady -SqlInfo $sqlInfo -Reason "revertir de $fromVersion a $toVersion" -CheckSharedAccess)
            Assert-BackupMatchesTarget -Backup $backup -SqlInfo $sqlInfo
            Test-BackupVerifyOnly -BackupFile ([string]$backup.archivo)
            Write-Host "  [OK] Respaldo previo verificado (existencia, SHA-256, RESTORE HEADERONLY/VERIFYONLY e identidad de instancia/base)." -ForegroundColor Green
        }

        # 2. Preparar carpeta staging de reversión (app.restaurando) con connectionStrings vigentes ANTES de tocar la base
        $stagingRestoreDir = Join-Path $InstallRoot "app.restaurando"
        if (Test-Path -LiteralPath $stagingRestoreDir) { Remove-Item -LiteralPath $stagingRestoreDir -Recurse -Force }
        Copy-Item -LiteralPath $previousDir -Destination $stagingRestoreDir -Recurse
        [void](Preserve-ConnectionStringsFromActiveApp -SourceAppDir $appDir -TargetAppDir $stagingRestoreDir)

        # 3. Respaldo de seguridad (sin retención) + persistencia ANTES de restaurar + restauración
        $safety = $null
        $revertedDir = Join-Path $InstallRoot ("app.revertida-" + ($fromVersion -replace '[^0-9A-Za-z.\-]', '_') + "-" + $stamp)
        if (-not $SkipDatabase) {
            $safety = Invoke-PreMigrationBackup -Reason "revertir de $fromVersion a $toVersion (respaldo de seguridad del estado actual)" -SqlInfo $sqlInfo

            # Persistir respaldo de seguridad y operacionEnCurso ANTES de ejecutar RESTORE
            $op = [ordered]@{}
            $op["tipo"] = "reversion"
            $op["fase"] = "restaurando_base"
            $op["iniciadaUtc"] = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
            $op["desdeVersion"] = $fromVersion
            $op["haciaVersion"] = $toVersion
            $op["servidorSql"] = $ServerInstance
            $op["serverName"] = $sqlInfo.ServerName
            $op["databaseName"] = $script:DatabaseName
            $op["respaldoRecuperacion"] = $safety
            $op["respaldoSeguridad"] = $safety
            $op["respaldoObjetivo"] = $backup
            $op["carpetaRevertida"] = $revertedDir
            $state["ultimoRespaldoSeguridadReversion"] = $safety
            $state["operacionEnCurso"] = $op
            Save-JsonFile -Path $statePath -Object $state

            try {
                Restore-DatabaseFromBackup -Backup $backup
            } catch {
                $restoreErr = $_.Exception.Message
                Remove-Item -LiteralPath $stagingRestoreDir -Recurse -Force -ErrorAction SilentlyContinue
                Write-Host "  [ERROR] Falló la restauración de base durante -Rollback: $restoreErr" -ForegroundColor Red
                Write-Host "  Intentando compensar restaurando el respaldo de seguridad ($($safety.archivo))..." -ForegroundColor Yellow
                try {
                    $state.operacionEnCurso["fase"] = "compensando"
                    Save-JsonFile -Path $statePath -Object $state
                    Restore-DatabaseFromBackup -Backup $safety -AllowNonOnlineTarget
                    $state.operacionEnCurso = $null
                    Add-History $state "reversion" $toVersion "FALLO" "Fallo al restaurar base; compensada desde respaldo de seguridad. Detalle: $restoreErr"
                    Save-JsonFile -Path $statePath -Object $state
                } catch {
                    # Dejar operacionEnCurso persistido para que el siguiente arranque recupere
                    throw "La restauración falló y la compensación automática también falló ($($_.Exception.Message)). Ejecute Install-Gym.ps1 -RecoverOnly para recuperar. Error original: $restoreErr"
                }
                throw "Reversión cancelada por error al restaurar la base; el estado previo ($fromVersion) fue compensado. Detalle: $restoreErr"
            }
        }

        # 4. Activación de carpetas con compensación ante fallo (p. ej. archivo bloqueado)
        if ($null -ne $state.operacionEnCurso) {
            $state.operacionEnCurso["fase"] = "activando_app"
            Save-JsonFile -Path $statePath -Object $state
        }
        $movedActiveToReverted = $false
        $movedStagingToActive = $false
        try {
            Move-GymDirectoryAtomic $appDir $revertedDir
            $movedActiveToReverted = $true
            Move-GymDirectoryAtomic $stagingRestoreDir $appDir
            $movedStagingToActive = $true
        } catch {
            $actErr = $_.Exception.Message
            Write-Host "  [ERROR] Falló la activación de carpetas durante -Rollback: $actErr" -ForegroundColor Red
            Write-Host "  Compensando carpetas y base de datos para mantener la versión $fromVersion coherente..." -ForegroundColor Yellow
            if ($null -ne $state.operacionEnCurso) {
                $state.operacionEnCurso["fase"] = "compensando"
                Save-JsonFile -Path $statePath -Object $state
            }
            if ($movedStagingToActive -and (Test-Path -LiteralPath $appDir)) {
                Remove-Item -LiteralPath $appDir -Recurse -Force -ErrorAction SilentlyContinue
            }
            if ($movedActiveToReverted -and (Test-Path -LiteralPath $revertedDir) -and -not (Test-Path -LiteralPath $appDir)) {
                try { Move-GymDirectoryAtomic $revertedDir $appDir } catch { }
            }
            if (Test-Path -LiteralPath $stagingRestoreDir) {
                Remove-Item -LiteralPath $stagingRestoreDir -Recurse -Force -ErrorAction SilentlyContinue
            }
            if (-not $SkipDatabase -and $null -ne $safety) {
                Restore-DatabaseFromBackup -Backup $safety -AllowNonOnlineTarget
            }
            $state.operacionEnCurso = $null
            Add-History $state "reversion" $toVersion "FALLO" "Fallo al activar carpetas; app y base compensadas a $fromVersion. Detalle: $actErr"
            Save-JsonFile -Path $statePath -Object $state
            throw "Reversión fallida al activar archivos; se compensaron carpetas y base de datos al estado previo ($fromVersion). Detalle: $actErr"
        }

        # 5. Consolidar estado final tras activación exitosa
        Remove-Item -LiteralPath $revertedDir -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $previousDir -Recurse -Force -ErrorAction SilentlyContinue
        $prevManifest = Join-Path $script:StateDir "manifest-anterior.json"
        if (Test-Path -LiteralPath $prevManifest) {
            Copy-Item -LiteralPath $prevManifest -Destination (Join-Path $script:StateDir "manifest-actual.json") -Force
            Remove-Item -LiteralPath $prevManifest -Force
        }
        [void](Set-GymInstallRootAcl -InstallRoot $InstallRoot -ResetSubPathOnly $appDir)

        $state.actual = $state.anterior
        $state.actual["reactivadaUtc"] = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        $state.anterior = $null
        if (-not $SkipDatabase) {
            $state.respaldoPrevioMigracion = $null
            $state["ultimoRespaldoSeguridadReversion"] = $safety
        }
        $state.operacionEnCurso = $null
        Add-History $state "reversion" $toVersion "OK" ("Desde $fromVersion; base restaurada: " + (-not $SkipDatabase))
        Save-JsonFile -Path $statePath -Object $state

        $manifest = $null
        $mPath = Join-Path $script:StateDir "manifest-actual.json"
        if (Test-Path -LiteralPath $mPath) { $manifest = Get-Content -LiteralPath $mPath -Raw -Encoding UTF8 | ConvertFrom-Json }
        $diag = Write-PuestoRecord -AppDir $appDir -Manifest $manifest -Action "reversion" -State $state -InstallRootPath $InstallRoot
        Write-Host "`n[OK] Reversión completada: versión activa $toVersion." -ForegroundColor Green
        if ($diag.errores -gt 0) { $script:ExitCode = 2 }
        return
    }

    # ================= INSTALACIÓN / ACTUALIZACIÓN =================
    if ([string]::IsNullOrWhiteSpace($PackagePath)) {
        $candidate = Split-Path -Parent $PSScriptRoot
        if (Test-Path -LiteralPath (Join-Path $candidate "manifest.json")) { $PackagePath = $candidate } else { throw "Indique -PackagePath (paquete .zip o directorio extraído)." }
    }
    Write-Step "Verificación del paquete"
    $resolvedPackagePath = (Resolve-Path -LiteralPath $PackagePath).Path
    $packageHash = ""
    if (Test-Path -LiteralPath $resolvedPackagePath -PathType Leaf) {
        # Verificar .sha256 publicado del ZIP antes de extraer nada
        $packageHash = Confirm-GymZipSha256 -ZipPath $resolvedPackagePath
        Write-Host "  [OK] Archivo .sha256 del paquete verificado: $packageHash" -ForegroundColor Green
    }
    $packageRoot = Expand-GymPackage -PackagePath $resolvedPackagePath -StagingRoot $script:WorkDir
    $extracted = -not ($resolvedPackagePath -eq $packageRoot)
    try {
        $manifest = Read-GymManifest -PackageRoot $packageRoot
        $problems = Test-GymPackageIntegrity -PackageRoot $packageRoot -Manifest $manifest
        if ($problems.Count -gt 0) {
            throw ("Paquete alterado o incompleto; instalación cancelada sin cambios:`n  - " + ($problems -join "`n  - "))
        }
        $newVersion = [string]$manifest.version
        Write-Host "  [OK] Integridad SHA-256 verificada (-Force): $(@($manifest.archivos).Count) archivos; versión $newVersion ($($manifest.arquitectura.ensambladoPrincipal))." -ForegroundColor Green

        $isUpdate = ($null -ne $state.actual) -and (Test-Path -LiteralPath $appDir -PathType Container)
        if ($isUpdate -and [string]$state.actual.version -eq $newVersion -and -not $Force) {
            Write-Host "  La versión $newVersion ya está activa. Use -Force para reinstalar. Sin cambios." -ForegroundColor Yellow
            return
        }
        $action = if ($isUpdate) { "actualizacion" } else { "instalacion" }
        Write-Host "  Operación: $action $(if ($isUpdate) { "desde $($state.actual.version) " })a $newVersion"

        # --- Prerrequisitos ---
        Write-Step "Prerrequisitos"
        $netRelease = Get-GymNetFrameworkRelease
        if ($netRelease -lt 528040) { throw ".NET Framework 4.8 no está instalado (Release $netRelease). Instálelo antes de continuar." }
        Write-Host "  [OK] .NET Framework 4.8 (Release $netRelease)" -ForegroundColor Green

        if ($isUpdate) {
            Assert-NoRunningGymProcesses -AppDir $appDir
        }

        # --- Preparar nueva carpeta de aplicación y validar SDK/config ANTES de tocar la base ---
        Write-Step "Preparación de la aplicación"
        $newAppDir = Join-Path $InstallRoot "app.nueva"
        if (Test-Path -LiteralPath $newAppDir) { Remove-Item -LiteralPath $newAppDir -Recurse -Force }
        Copy-Item -LiteralPath (Join-Path $packageRoot "app") -Destination $newAppDir -Recurse
        try {
            $sdkSources = @($VendorSdkPath)
            if ($isUpdate) { $sdkSources += $appDir }
            $sdkCopied = Copy-VendorSdk -TargetAppDir $newAppDir -SourceDirs $sdkSources
            $sdkProblems = Test-GymVendorSdkIntegrity -AppDirectory $newAppDir -Manifest $manifest -AllowMissing:$AllowMissingVendorSdk
            if ($sdkProblems.Count -gt 0) {
                throw ("Validación del SDK DigitalPersona fallida; instalación cancelada sin cambios:`n  - " + ($sdkProblems -join "`n  - "))
            }
            $sdkMissing = @((Get-GymVendorSdkFileNames) | Where-Object { $sdkCopied -notcontains $_ })
            if ($sdkMissing.Count -gt 0) {
                Write-Warning "Faltan DLL del SDK DigitalPersona: $($sdkMissing -join ', ') (-AllowMissingVendorSdk activo; el diagnóstico lo registrará como ERROR)."
            } else {
                Write-Host "  [OK] SDK del fabricante verificado (versión y SHA-256 exactos): $($sdkCopied -join ', ')" -ForegroundColor Green
            }

            # Configuración: conservar connectionStrings (cifrada verbatim o texto plano) en actualización;
            # en instalación nueva, escribir autenticación integrada contra ServerInstance.
            $preservedSec = $null
            if ($isUpdate) {
                $preservedSec = Preserve-ConnectionStringsFromActiveApp -SourceAppDir $appDir -TargetAppDir $newAppDir
            }
            if ($null -eq $preservedSec -or (-not $preservedSec.IsEncrypted -and $preservedSec.ConnectionStrings.Count -eq 0)) {
                $defaultConns = @{ GymDbConnection = @{ connectionString = "Data Source=$ServerInstance;Initial Catalog=$($script:DatabaseName);Integrated Security=True"; providerName = "System.Data.SqlClient" } }
                Write-Host "  Cadena GymDbConnection: autenticación integrada contra $ServerInstance."
                foreach ($cfg in @("Sistema_Gimnasio.exe.config", "BiometricApp.exe.config")) {
                    $p = Join-Path $newAppDir $cfg
                    if (Test-Path -LiteralPath $p) { Set-GymConnectionStrings -ConfigPath $p -ConnectionStrings $defaultConns }
                }
            }

            # Validación temprana de SQL / modo red / alineación de instancia ANTES de modificar nada en SQL
            $sqlInfo = $null
            if (-not $SkipDatabase) {
                $isRemotePre = Test-GymIsRemoteSqlInstance -ServerInstance $ServerInstance
                if ($isRemotePre -and -not [string]::IsNullOrWhiteSpace($BackupDirectory) -and -not (Test-GymUncPath -Path $BackupDirectory)) {
                    throw "En modo red (instancia remota '$ServerInstance'), -BackupDirectory debe ser una ruta UNC compartida (\\servidor\recurso\...) accesible por el servicio SQL Server y por este puesto. Ruta local rechazada: '$BackupDirectory'."
                }
                $sqlInfo = Get-GymSqlInstanceInfo -ServerInstance $ServerInstance -Database $script:DatabaseName
                if (-not $sqlInfo.DatabaseExists -and -not $InitializeDatabase) {
                    throw "La base [$($script:DatabaseName)] no existe en $ServerInstance. Use -InitializeDatabase para crearla desde database\SistemaGimnasio.sql (verifique la instancia)."
                }
                if ($sqlInfo.DatabaseExists) {
                    if (-not $sqlInfo.DatabaseStatus.Equals("ONLINE", [System.StringComparison]::OrdinalIgnoreCase)) {
                        throw "La base [$($script:DatabaseName)] en '$($sqlInfo.ServerName)' está en estado '$($sqlInfo.DatabaseStatus)' (se requiere ONLINE). Si hubo una operación interrumpida, ejecute con -RecoverOnly."
                    }
                    if ($isUpdate) {
                        Assert-AppConnectionMatchesTarget -AppDir $appDir -SqlInfo $sqlInfo
                    }
                    [void](Assert-BackupDirectoryReady -SqlInfo $sqlInfo -Reason "migrar a $newVersion" -CheckSharedAccess)
                }
            }
        } catch {
            Remove-Item -LiteralPath $newAppDir -Recurse -Force -ErrorAction SilentlyContinue
            throw
        }

        # --- Base de datos ---
        $appliedMigrations = @()
        $preBackup = $null
        $previousBackupRecord = $state.respaldoPrevioMigracion
        $dbCreated = $false
        if (-not $SkipDatabase) {
            Write-Step "Base de datos [$($script:DatabaseName)] en $ServerInstance"
            if (-not $sqlInfo.DatabaseExists) {
                if (-not [string]::IsNullOrWhiteSpace($DataDirectory)) {
                    if ($DataDirectory -match "'") { throw "La ruta -DataDirectory ('$DataDirectory') no puede contener comillas simples." }
                    if (-not (Test-Path -LiteralPath $DataDirectory)) { New-Item -ItemType Directory -Path $DataDirectory -Force | Out-Null }
                    $resolvedDataDir = (Resolve-Path -LiteralPath $DataDirectory).Path
                    $mdfPath = Join-Path $resolvedDataDir "$($script:DatabaseName).mdf"
                    $ldfPath = Join-Path $resolvedDataDir "$($script:DatabaseName)_log.ldf"
                    Write-Host "  Creando archivos físicos de [$($script:DatabaseName)] en $resolvedDataDir..."
                    $createDbQuery = "IF DB_ID(N'$($script:DatabaseName)') IS NULL CREATE DATABASE [$($script:DatabaseName)] ON (NAME = N'$($script:DatabaseName)', FILENAME = N'$mdfPath') LOG ON (NAME = N'$($script:DatabaseName)_log', FILENAME = N'$ldfPath');"
                    [void](Invoke-GymSqlcmd -SqlcmdExe $script:SqlcmdExe -ServerInstance $ServerInstance -Database "master" -Query $createDbQuery -Description "Creación de base en -DataDirectory")
                }
                Write-Host "  Creando base desde database\SistemaGimnasio.sql..."
                [void](Invoke-GymSqlcmd -SqlcmdExe $script:SqlcmdExe -ServerInstance $ServerInstance -Database "master" -InputFile (Join-Path $packageRoot "database\SistemaGimnasio.sql") -Description "Creación de esquema inicial")
                $dbCreated = $true
            } else {
                $preBackup = Invoke-PreMigrationBackup -Reason "migrar a $newVersion" -SqlInfo $sqlInfo
                $preBackup["paraVersion"] = $newVersion
                $preBackup["desdeVersion"] = $(if ($isUpdate) { [string]$state.actual.version } else { "" })

                # Registrar respaldo y operacionEnCurso ANTES de migrar
                $op = [ordered]@{}
                $op["tipo"] = $action
                $op["fase"] = "migrando"
                $op["iniciadaUtc"] = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
                $op["desdeVersion"] = $(if ($isUpdate) { [string]$state.actual.version } else { "" })
                $op["haciaVersion"] = $newVersion
                $op["servidorSql"] = $ServerInstance
                $op["serverName"] = $sqlInfo.ServerName
                $op["databaseName"] = $script:DatabaseName
                $op["respaldoRecuperacion"] = $preBackup
                $op["respaldoPrevioOriginal"] = $previousBackupRecord
                $state.respaldoPrevioMigracion = $preBackup
                $state.operacionEnCurso = $op
                Save-JsonFile -Path $statePath -Object $state
            }
            try {
                $appliedMigrations = Invoke-Migrations -PackageRoot $packageRoot
                Write-Host "  [OK] Migraciones aplicadas (idempotentes): $($appliedMigrations -join ', ')" -ForegroundColor Green
                if (-not [string]::IsNullOrWhiteSpace($AppSqlUser)) {
                    Write-Host "  Aplicando privilegios mínimos (rl_GymAppRuntime) a [$AppSqlUser]..."
                    [void](Invoke-GymSqlcmd -SqlcmdExe $script:SqlcmdExe -ServerInstance $ServerInstance -Database $script:DatabaseName -InputFile (Join-Path $packageRoot "scripts\Configure-SqlLeastPrivilege.sql") -Variables @("AppSqlUser=`"$AppSqlUser`"") -Description "Configure-SqlLeastPrivilege.sql")
                    Write-Host "  [OK] rl_GymAppRuntime configurado para [$AppSqlUser]" -ForegroundColor Green
                }
            } catch {
                $failure = $_.Exception.Message
                Write-Host "  [ERROR] $failure" -ForegroundColor Red
                if ($null -ne $preBackup) {
                    Write-Host "  Restaurando la base desde el respaldo previo a la migración..." -ForegroundColor Yellow
                    if ($null -ne $state.operacionEnCurso) {
                        $state.operacionEnCurso["fase"] = "compensando"
                        Save-JsonFile -Path $statePath -Object $state
                    }
                    Restore-DatabaseFromBackup -Backup $preBackup -AllowNonOnlineTarget
                    $state.respaldoPrevioMigracion = $previousBackupRecord
                }
                $state.operacionEnCurso = $null
                Remove-Item -LiteralPath $newAppDir -Recurse -Force -ErrorAction SilentlyContinue
                Add-History $state $action $newVersion "FALLO" $failure
                Save-JsonFile -Path $statePath -Object $state
                throw "Migración fallida; la base se restauró al estado previo y la aplicación activa no se modificó. Detalle: $failure"
            }
        }

        # --- Activación atómica con compensación: app -> app.anterior, app.nueva -> app ---
        Write-Step "Activación de la versión $newVersion"
        $prevBackupFolder = Join-Path $InstallRoot ("app.anterior.prev-" + $stamp)
        if ($null -ne $state.operacionEnCurso) {
            $state.operacionEnCurso["fase"] = "activando_app"
            $state.operacionEnCurso["carpetaRespaldoAnterior"] = $prevBackupFolder
            Save-JsonFile -Path $statePath -Object $state
        }
        $movedOldPrev = $false
        $movedActiveToPrev = $false
        $movedNewToActive = $false
        $savedPrevState = $state.anterior
        $hadOrphanApp = (-not $isUpdate) -and (Test-Path -LiteralPath $appDir)
        try {
            if ($isUpdate -or $hadOrphanApp) {
                if (Test-Path -LiteralPath $previousDir) {
                    Move-GymDirectoryAtomic $previousDir $prevBackupFolder
                    $movedOldPrev = $true
                }
                Move-GymDirectoryAtomic $appDir $previousDir
                $movedActiveToPrev = $true
            }
            Move-GymDirectoryAtomic $newAppDir $appDir
            $movedNewToActive = $true
        } catch {
            $actFailure = $_.Exception.Message
            Write-Host "  [ERROR] Falló la activación de la versión ${newVersion}: $actFailure" -ForegroundColor Red
            Write-Host "  Compensando carpetas y base de datos al estado previo..." -ForegroundColor Yellow
            if ($null -ne $state.operacionEnCurso) {
                $state.operacionEnCurso["fase"] = "compensando"
                Save-JsonFile -Path $statePath -Object $state
            }
            if ($movedNewToActive -and (Test-Path -LiteralPath $appDir)) {
                Remove-Item -LiteralPath $appDir -Recurse -Force -ErrorAction SilentlyContinue
            }
            if ($movedActiveToPrev -and (Test-Path -LiteralPath $previousDir) -and -not (Test-Path -LiteralPath $appDir)) {
                try { Move-GymDirectoryAtomic $previousDir $appDir } catch { }
            }
            if ($movedOldPrev -and (Test-Path -LiteralPath $prevBackupFolder) -and -not (Test-Path -LiteralPath $previousDir)) {
                try { Move-GymDirectoryAtomic $prevBackupFolder $previousDir } catch { }
            }
            if (Test-Path -LiteralPath $newAppDir) {
                Remove-Item -LiteralPath $newAppDir -Recurse -Force -ErrorAction SilentlyContinue
            }
            if (-not $SkipDatabase -and $null -ne $preBackup) {
                Restore-DatabaseFromBackup -Backup $preBackup -AllowNonOnlineTarget
                $state.respaldoPrevioMigracion = $previousBackupRecord
            }
            $state.anterior = $savedPrevState
            $state.operacionEnCurso = $null
            Add-History $state $action $newVersion "FALLO" "Fallo al activar archivos; app y base compensadas al estado previo. Detalle: $actFailure"
            Save-JsonFile -Path $statePath -Object $state
            throw "Activación fallida; la base y las carpetas fueron compensadas al estado previo. Detalle: $actFailure"
        }

        # Activación exitosa: limpiar respaldo temporal de app.anterior y consolidar estado
        if ($movedOldPrev -and (Test-Path -LiteralPath $prevBackupFolder)) {
            Remove-Item -LiteralPath $prevBackupFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
        if ($isUpdate) {
            $state.anterior = $state.actual
            $curManifest = Join-Path $script:StateDir "manifest-actual.json"
            if (Test-Path -LiteralPath $curManifest) { Copy-Item -LiteralPath $curManifest -Destination (Join-Path $script:StateDir "manifest-anterior.json") -Force }
        } elseif ($hadOrphanApp) {
            $orphan = [ordered]@{}
            $orphan["version"] = "desconocida"
            $orphan["nota"] = "Carpeta app existente sin registro previo"
            $state.anterior = $orphan
        }
        Copy-Item -LiteralPath (Join-Path $packageRoot "manifest.json") -Destination (Join-Path $script:StateDir "manifest-actual.json") -Force
        [void](Set-GymInstallRootAcl -InstallRoot $InstallRoot -ResetSubPathOnly $appDir)

        $actualInfo = [ordered]@{}
        $actualInfo["version"] = $newVersion
        $actualInfo["commit"] = [string]$manifest.commit
        $actualInfo["arquitectura"] = [string]$manifest.arquitectura.ensambladoPrincipal
        $actualInfo["instaladaUtc"] = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        $actualInfo["paquete"] = [System.IO.Path]::GetFileName($PackagePath)
        $actualInfo["paqueteSha256"] = $packageHash
        $actualInfo["migracionesAplicadas"] = $appliedMigrations
        $actualInfo["baseCreada"] = $dbCreated
        $actualInfo["servidorSql"] = $ServerInstance
        $actualInfo["serverNameSql"] = $(if ($null -ne $sqlInfo) { [string]$sqlInfo.ServerName } else { "" })
        $actualInfo["huellaAplicacion"] = (Get-AppFingerprint -AppDir $appDir)
        $state.actual = $actualInfo
        if (-not $isUpdate -and $null -ne $preBackup) {
            $state.respaldoPrevioMigracion = $preBackup
        }
        $state.operacionEnCurso = $null
        Add-History $state $action $newVersion "OK" ("Migraciones: " + ($appliedMigrations -join ","))
        Save-JsonFile -Path $statePath -Object $state

        $diag = Write-PuestoRecord -AppDir $appDir -Manifest $manifest -Action $action -State $state -InstallRootPath $InstallRoot
        Write-Host "`n[OK] $action completada: versión activa $newVersion en $appDir." -ForegroundColor Green
        if ($diag.errores -gt 0) {
            Write-Warning "El diagnóstico registró $($diag.errores) error(es); revise Docs\TROUBLESHOOTING.md antes de operar."
            $script:ExitCode = 2
        }
    } finally {
        if ($extracted -and (Test-Path -LiteralPath $packageRoot)) { Remove-Item -LiteralPath $packageRoot -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

try {
    Invoke-GymInstallMain
} catch {
    Write-Host "`n[ERROR] $($_.Exception.Message)" -ForegroundColor Red
    $script:ExitCode = 1
} finally {
    if ($script:TranscriptStarted) { try { Stop-Transcript | Out-Null } catch { } }
}
exit $script:ExitCode
