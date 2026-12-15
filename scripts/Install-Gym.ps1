<#
.SYNOPSIS
    Instala, actualiza, revierte o diagnostica Sistema Gimnasio en un puesto Windows a partir del paquete versionado (Issue #14).
.DESCRIPTION
    Estructura en el puesto (InstallRoot):
      app\              versión activa (accesos directos apuntan a app\Sistema_Gimnasio.exe)
      app.anterior\     versión previa conservada para -Rollback (un nivel)
      estado\instalacion.json   versión activa/previa, arquitectura, respaldo previo a migración e historial
      estado\registro-puesto-<fecha>.json  registro del puesto: versión, arquitectura, driver/lector, compatibilidad y diagnóstico
      logs\             transcripción de cada ejecución
      staging\          extracción temporal del paquete (se limpia)

    Instalación nueva:   verifica SHA-256 del paquete, prerrequisitos, crea la base si se pide (-InitializeDatabase),
                         aplica migraciones idempotentes, configura privilegios mínimos (-AppSqlUser), copia la app,
                         incorpora el SDK del fabricante (-VendorSdkPath), escribe la cadena de conexión y diagnostica.
    Actualización:       respaldo verificado previo a migración con scripts/Backup-Database.ps1 (sin modificarlo),
                         migraciones, conserva la configuración (connectionStrings) y el SDK de la versión activa,
                         rota app -> app.anterior. Si una migración falla, restaura el respaldo y NO cambia la app.
    -Rollback:           reactiva app.anterior y restaura la base desde el respaldo tomado antes de la migración
                         de la versión activa. Antes de restaurar toma un respaldo de seguridad del estado actual.
    -DiagnoseOnly:       solo verificación inicial / diagnóstico del puesto instalado.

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
    Carpeta para el respaldo previo a la migración (obligatoria si la base ya existe y no se usa -SkipDatabase).
.PARAMETER InitializeDatabase
    Permite crear la base desde database\SistemaGimnasio.sql si no existe (si no, falla cerrada para evitar
    crear una base vacía en una instancia equivocada).
.PARAMETER AppSqlUser
    Login SQL (o Windows) ya existente al que aplicar scripts\Configure-SqlLeastPrivilege.sql (rol rl_GymAppRuntime).
.PARAMETER VendorSdkPath
    Carpeta del SDK/RTE DigitalPersona obtenido por el canal oficial donde buscar DPUruNet.dll, DPCtlUruNet.dll, DPXUru.dll y DPCtlXUru.dll.
.PARAMETER AllowMissingVendorSdk
    Permite terminar la instalación sin las DLL del fabricante (el diagnóstico lo registra como ERROR).
.PARAMETER SkipDatabase
    No toca la base de datos (ni migraciones ni restauración).
.PARAMETER SqlcmdPath
    Ruta explícita a sqlcmd.exe.
.PARAMETER Force
    Reinstala aunque la versión del paquete coincida con la activa.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install-Gym.ps1 -ConfigFile config\entorno-monopuesto.psd1 -VendorSdkPath "C:\SDK\DigitalPersona" -InitializeDatabase
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install-Gym.ps1 -PackagePath .\SistemaGimnasio-1.0.1.0-abc1234-AnyCPU.zip -BackupDirectory D:\Respaldos\Gym
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install-Gym.ps1 -Rollback -BackupDirectory D:\Respaldos\Gym
#>
[CmdletBinding()]
param(
    [string]$PackagePath = "",
    [string]$InstallRoot = "",
    [string]$ConfigFile = "",
    [string]$ServerInstance = "",
    [string]$BackupDirectory = "",
    [switch]$InitializeDatabase,
    [string]$AppSqlUser = "",
    [string]$VendorSdkPath = "",
    [switch]$AllowMissingVendorSdk,
    [switch]$SkipDatabase,
    [string]$SqlcmdPath = "",
    [switch]$Rollback,
    [switch]$DiagnoseOnly,
    [switch]$Force
)

$ErrorActionPreference = "Stop"
Import-Module (Join-Path $PSScriptRoot "GymPackage.Common.psm1") -Force

$script:DatabaseName = Get-GymDatabaseName
$script:ExitCode = 0
$script:TranscriptStarted = $false

function Write-Step([string]$Message) { Write-Host "`n==> $Message" -ForegroundColor Cyan }

function Save-JsonFile([string]$Path, $Object) {
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, ($Object | ConvertTo-Json -Depth 12), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function ConvertTo-Hashtable($Object) {
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) { return $Object }
    $h = [ordered]@{}
    foreach ($p in $Object.PSObject.Properties) { $h[$p.Name] = $p.Value }
    return $h
}

function Get-InstallState([string]$StatePath) {
    if (-not (Test-Path -LiteralPath $StatePath -PathType Leaf)) {
        return [ordered]@{ formatoEstado = 1; actual = $null; anterior = $null; respaldoPrevioMigracion = $null; historial = @(); ultimoRespaldoSeguridadReversion = $null }
    }
    $raw = Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
    return [ordered]@{
        formatoEstado = 1
        actual = (ConvertTo-Hashtable $raw.actual)
        anterior = (ConvertTo-Hashtable $raw.anterior)
        respaldoPrevioMigracion = (ConvertTo-Hashtable $raw.respaldoPrevioMigracion)
        historial = @($raw.historial)
        ultimoRespaldoSeguridadReversion = (ConvertTo-Hashtable $raw.ultimoRespaldoSeguridadReversion)
    }
}

function Add-History($State, [string]$Action, [string]$Version, [string]$Result, [string]$Detail = "") {
    $State.historial = @($State.historial) + @([ordered]@{
        accion = $Action; version = $Version; resultado = $Result; detalle = $Detail
        fechaUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        usuario = "$env:USERDOMAIN\$env:USERNAME"; equipo = $env:COMPUTERNAME
    })
}

function Invoke-PreMigrationBackup([string]$Reason) {
    if ([string]::IsNullOrWhiteSpace($BackupDirectory)) {
        throw "Se requiere -BackupDirectory (o BackupDirectory en -ConfigFile) para respaldar [$($script:DatabaseName)] antes de $Reason. Operación cancelada sin cambios."
    }
    if (-not (Test-Path -LiteralPath $BackupDirectory)) { New-Item -ItemType Directory -Path $BackupDirectory -Force | Out-Null }
    $backupScript = Join-Path $PSScriptRoot "Backup-Database.ps1"
    if (-not (Test-Path -LiteralPath $backupScript)) { throw "No se encontró $backupScript." }
    Write-Host "  Respaldo verificado con scripts\Backup-Database.ps1 ($Reason)..."
    $psArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $backupScript,
        "-ServerInstance", $ServerInstance, "-BackupDirectory", $BackupDirectory)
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
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "El respaldo reportado no existe en disco: $file" }
    return [ordered]@{
        archivo = (Get-Item -LiteralPath $file).FullName
        sha256 = Get-GymFileSha256 -Path $file
        fechaUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        motivo = $Reason
    }
}

function Restore-DatabaseFromBackup($Backup) {
    $file = [string]$Backup.archivo
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "No existe el respaldo a restaurar: $file" }
    if ($Backup.sha256 -and (Get-GymFileSha256 -Path $file) -ne [string]$Backup.sha256) {
        throw "El SHA-256 del respaldo '$file' no coincide con el registrado; restauración cancelada."
    }
    $restoreSql = Join-Path $script:WorkDir ("restaurar-" + [Guid]::NewGuid().ToString("N").Substring(0, 8) + ".sql")
    $sql = @'
SET NOCOUNT ON;
SET XACT_ABORT ON;
DECLARE @Archivo NVARCHAR(4000) = N'$(BackupFile)';
RESTORE VERIFYONLY FROM DISK = @Archivo WITH CHECKSUM;
BEGIN TRY
    IF DB_ID(N'SistemaGimnasio') IS NOT NULL
        ALTER DATABASE [SistemaGimnasio] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    RESTORE DATABASE [SistemaGimnasio] FROM DISK = @Archivo WITH REPLACE, CHECKSUM, RECOVERY;
    ALTER DATABASE [SistemaGimnasio] SET MULTI_USER;
    PRINT N'RESTORE_DONE=OK';
END TRY
BEGIN CATCH
    IF DB_ID(N'SistemaGimnasio') IS NOT NULL AND DATABASEPROPERTYEX(N'SistemaGimnasio', 'UserAccess') = 'SINGLE_USER'
        ALTER DATABASE [SistemaGimnasio] SET MULTI_USER;
    THROW;
END CATCH;
'@
    [System.IO.File]::WriteAllText($restoreSql, $sql, (New-Object System.Text.UTF8Encoding($true)))
    try {
        $lines = Invoke-GymSqlcmd -SqlcmdExe $script:SqlcmdExe -ServerInstance $ServerInstance -Database "master" -InputFile $restoreSql -Variables @("BackupFile=`"$file`"") -Description "Restauración de [$($script:DatabaseName)]"
        if (-not ($lines | Where-Object { $_ -match '^\s*RESTORE_DONE=OK\s*$' })) { throw "La restauración no confirmó RESTORE_DONE=OK." }
        Write-Host "  [OK] Base [$($script:DatabaseName)] restaurada desde $file" -ForegroundColor Green
    } finally {
        Remove-Item -LiteralPath $restoreSql -Force -ErrorAction SilentlyContinue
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

function Write-PuestoRecord([string]$AppDir, $Manifest, [string]$Action) {
    Write-Step "Verificación inicial y diagnóstico del puesto"
    $diag = Invoke-GymDiagnostics -AppDirectory $AppDir -Manifest $Manifest -SkipDatabase:$SkipDatabase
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

    if (-not (Test-Path -LiteralPath $InstallRoot)) { New-Item -ItemType Directory -Path $InstallRoot -Force | Out-Null }
    $InstallRoot = (Resolve-Path -LiteralPath $InstallRoot).Path
    $appDir = Join-Path $InstallRoot "app"
    $previousDir = Join-Path $InstallRoot "app.anterior"
    $script:StateDir = Join-Path $InstallRoot "estado"
    $statePath = Join-Path $script:StateDir "instalacion.json"
    $logsDir = Join-Path $InstallRoot "logs"
    $script:WorkDir = Join-Path $InstallRoot "staging"
    foreach ($d in @($script:StateDir, $logsDir, $script:WorkDir)) { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null } }

    $stamp = (Get-Date).ToUniversalTime().ToString("yyyyMMdd_HHmmss")
    try { Start-Transcript -LiteralPath (Join-Path $logsDir "install-$stamp.log") -Append | Out-Null; $script:TranscriptStarted = $true } catch { $script:TranscriptStarted = $false }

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
        $diag = Write-PuestoRecord -AppDir $appDir -Manifest $manifest -Action "diagnostico"
        if ($diag.errores -gt 0) { $script:ExitCode = 2 }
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

        $backup = $state.respaldoPrevioMigracion
        $restoreDb = (-not $SkipDatabase) -and ($null -ne $backup) -and ([string]$backup.paraVersion -eq $fromVersion)
        if (-not $SkipDatabase -and -not $restoreDb) {
            Write-Warning "No hay respaldo previo a la migración de $fromVersion registrado; solo se revertirá la aplicación."
        }
        $safety = $null
        if ($restoreDb) {
            $safety = Invoke-PreMigrationBackup -Reason "revertir de $fromVersion a $toVersion (respaldo de seguridad del estado actual)"
            Restore-DatabaseFromBackup -Backup $backup
        }

        # Conservar la configuración vigente y rotar carpetas
        $currentConnections = Get-GymConnectionStrings -ConfigPath (Join-Path $appDir "Sistema_Gimnasio.exe.config")
        $revertedDir = Join-Path $InstallRoot ("app.revertida-" + ($fromVersion -replace '[^0-9A-Za-z.\-]', '_') + "-" + $stamp)
        Move-Item -LiteralPath $appDir -Destination $revertedDir
        Move-Item -LiteralPath $previousDir -Destination $appDir
        if ($currentConnections.Count -gt 0) {
            foreach ($cfg in @("Sistema_Gimnasio.exe.config", "BiometricApp.exe.config")) {
                $p = Join-Path $appDir $cfg
                if (Test-Path -LiteralPath $p) { Set-GymConnectionStrings -ConfigPath $p -ConnectionStrings $currentConnections }
            }
        }
        Remove-Item -LiteralPath $revertedDir -Recurse -Force -ErrorAction SilentlyContinue
        $prevManifest = Join-Path $script:StateDir "manifest-anterior.json"
        if (Test-Path -LiteralPath $prevManifest) { Copy-Item -LiteralPath $prevManifest -Destination (Join-Path $script:StateDir "manifest-actual.json") -Force; Remove-Item -LiteralPath $prevManifest -Force }

        $state.actual = $state.anterior
        $state.actual["reactivadaUtc"] = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        $state.anterior = $null
        if ($restoreDb) {
            $state.respaldoPrevioMigracion = $null
            $state["ultimoRespaldoSeguridadReversion"] = $safety
        }
        Add-History $state "reversion" $toVersion "OK" ("Desde $fromVersion; base restaurada: " + $restoreDb)
        Save-JsonFile -Path $statePath -Object $state

        $manifest = $null
        $mPath = Join-Path $script:StateDir "manifest-actual.json"
        if (Test-Path -LiteralPath $mPath) { $manifest = Get-Content -LiteralPath $mPath -Raw -Encoding UTF8 | ConvertFrom-Json }
        $diag = Write-PuestoRecord -AppDir $appDir -Manifest $manifest -Action "reversion"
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
    $packageRoot = Expand-GymPackage -PackagePath $PackagePath -StagingRoot $script:WorkDir
    $extracted = -not ((Resolve-Path -LiteralPath $PackagePath).Path -eq $packageRoot)
    try {
        $manifest = Read-GymManifest -PackageRoot $packageRoot
        $problems = Test-GymPackageIntegrity -PackageRoot $packageRoot -Manifest $manifest
        if ($problems.Count -gt 0) {
            throw ("Paquete alterado o incompleto; instalación cancelada sin cambios:`n  - " + ($problems -join "`n  - "))
        }
        $newVersion = [string]$manifest.version
        Write-Host "  [OK] Integridad SHA-256 verificada: $(@($manifest.archivos).Count) archivos; versión $newVersion ($($manifest.arquitectura.ensambladoPrincipal))." -ForegroundColor Green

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

        # --- Preparar nueva carpeta de aplicación (aún no activa) ---
        Write-Step "Preparación de la aplicación"
        $newAppDir = Join-Path $InstallRoot "app.nueva"
        if (Test-Path -LiteralPath $newAppDir) { Remove-Item -LiteralPath $newAppDir -Recurse -Force }
        Copy-Item -LiteralPath (Join-Path $packageRoot "app") -Destination $newAppDir -Recurse
        $sdkSources = @($VendorSdkPath)
        if ($isUpdate) { $sdkSources += $appDir }
        $sdkCopied = Copy-VendorSdk -TargetAppDir $newAppDir -SourceDirs $sdkSources
        $sdkMissing = @((Get-GymVendorSdkFileNames) | Where-Object { $sdkCopied -notcontains $_ })
        if ($sdkMissing.Count -gt 0) {
            $msg = "Faltan DLL del SDK DigitalPersona: $($sdkMissing -join ', '). Obténgalas por el canal oficial (vendor-sdk\LEEME.txt) e indique -VendorSdkPath."
            if (-not $AllowMissingVendorSdk) {
                Remove-Item -LiteralPath $newAppDir -Recurse -Force
                throw "$msg Instalación cancelada sin cambios."
            }
            Write-Warning $msg
        } else {
            Write-Host "  [OK] SDK del fabricante incorporado: $($sdkCopied -join ', ')" -ForegroundColor Green
        }

        # Configuración: conservar connectionStrings de la versión activa; en instalación nueva, escribirla desde la instancia.
        $connections = @{}
        if ($isUpdate) {
            $connections = Get-GymConnectionStrings -ConfigPath (Join-Path $appDir "Sistema_Gimnasio.exe.config")
            Write-Host "  Se conserva la configuración de conexión de la versión activa ($($connections.Count) cadena(s))."
        }
        if ($connections.Count -eq 0) {
            $connections = @{ GymDbConnection = @{ connectionString = "Data Source=$ServerInstance;Initial Catalog=$($script:DatabaseName);Integrated Security=True"; providerName = "System.Data.SqlClient" } }
            Write-Host "  Cadena GymDbConnection: autenticación integrada contra $ServerInstance."
        }
        foreach ($cfg in @("Sistema_Gimnasio.exe.config", "BiometricApp.exe.config")) {
            $p = Join-Path $newAppDir $cfg
            if (Test-Path -LiteralPath $p) { Set-GymConnectionStrings -ConfigPath $p -ConnectionStrings $connections }
        }

        # --- Base de datos ---
        $appliedMigrations = @()
        $preBackup = $null
        $previousBackupRecord = $state.respaldoPrevioMigracion
        $dbCreated = $false
        if (-not $SkipDatabase) {
            Write-Step "Base de datos [$($script:DatabaseName)] en $ServerInstance"
            $exists = (Get-GymSqlScalar -SqlcmdExe $script:SqlcmdExe -ServerInstance $ServerInstance -Query "SELECT CASE WHEN DB_ID(N'$($script:DatabaseName)') IS NULL THEN 0 ELSE 1 END;") -eq "1"
            if (-not $exists) {
                if (-not $InitializeDatabase) {
                    Remove-Item -LiteralPath $newAppDir -Recurse -Force
                    throw "La base [$($script:DatabaseName)] no existe en $ServerInstance. Use -InitializeDatabase para crearla desde database\SistemaGimnasio.sql (verifique la instancia)."
                }
                Write-Host "  Creando base desde database\SistemaGimnasio.sql..."
                [void](Invoke-GymSqlcmd -SqlcmdExe $script:SqlcmdExe -ServerInstance $ServerInstance -Database "master" -InputFile (Join-Path $packageRoot "database\SistemaGimnasio.sql") -Description "Creación de esquema inicial")
                $dbCreated = $true
            } else {
                $previousBackupRecord = $state.respaldoPrevioMigracion
                $preBackup = Invoke-PreMigrationBackup -Reason "migrar a $newVersion"
                $preBackup["paraVersion"] = $newVersion
                $preBackup["desdeVersion"] = $(if ($isUpdate) { [string]$state.actual.version } else { "" })
                # Registrar el respaldo ANTES de migrar para que una interrupción permita revertir.
                $state.respaldoPrevioMigracion = $preBackup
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
                    Restore-DatabaseFromBackup -Backup $preBackup
                    # La versión activa no cambió: se conserva el respaldo que permite revertirla.
                    $state.respaldoPrevioMigracion = $previousBackupRecord
                }
                Remove-Item -LiteralPath $newAppDir -Recurse -Force -ErrorAction SilentlyContinue
                Add-History $state $action $newVersion "FALLO" $failure
                Save-JsonFile -Path $statePath -Object $state
                throw "Migración fallida; la base se restauró al estado previo y la aplicación activa no se modificó. Detalle: $failure"
            }
        }

        # --- Activación: app -> app.anterior, app.nueva -> app ---
        Write-Step "Activación de la versión $newVersion"
        if ($isUpdate) {
            if (Test-Path -LiteralPath $previousDir) { Remove-Item -LiteralPath $previousDir -Recurse -Force }
            Move-Item -LiteralPath $appDir -Destination $previousDir
            $state.anterior = $state.actual
            $curManifest = Join-Path $script:StateDir "manifest-actual.json"
            if (Test-Path -LiteralPath $curManifest) { Copy-Item -LiteralPath $curManifest -Destination (Join-Path $script:StateDir "manifest-anterior.json") -Force }
        } elseif (Test-Path -LiteralPath $appDir) {
            # Carpeta app huérfana sin estado registrado: se conserva como anterior sin versión conocida.
            if (Test-Path -LiteralPath $previousDir) { Remove-Item -LiteralPath $previousDir -Recurse -Force }
            Move-Item -LiteralPath $appDir -Destination $previousDir
            $state.anterior = [ordered]@{ version = "desconocida"; nota = "Carpeta app existente sin registro previo" }
        }
        Move-Item -LiteralPath $newAppDir -Destination $appDir
        Copy-Item -LiteralPath (Join-Path $packageRoot "manifest.json") -Destination (Join-Path $script:StateDir "manifest-actual.json") -Force

        $packageHash = ""
        if ($extracted) { $packageHash = Get-GymFileSha256 -Path (Resolve-Path -LiteralPath $PackagePath).Path }
        $state.actual = [ordered]@{
            version = $newVersion
            commit = [string]$manifest.commit
            arquitectura = [string]$manifest.arquitectura.ensambladoPrincipal
            instaladaUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
            paquete = [System.IO.Path]::GetFileName($PackagePath)
            paqueteSha256 = $packageHash
            migracionesAplicadas = $appliedMigrations
            baseCreada = $dbCreated
            servidorSql = $ServerInstance
            huellaAplicacion = (Get-AppFingerprint -AppDir $appDir)
        }
        if (-not $isUpdate -and $null -ne $preBackup) {
            # Instalación sobre una base existente: el respaldo queda registrado, pero no hay app previa a la que revertir.
            $state.respaldoPrevioMigracion = $preBackup
        }
        Add-History $state $action $newVersion "OK" ("Migraciones: " + ($appliedMigrations -join ","))
        Save-JsonFile -Path $statePath -Object $state

        $diag = Write-PuestoRecord -AppDir $appDir -Manifest $manifest -Action $action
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
