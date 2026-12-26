<#
.SYNOPSIS
    Instala, actualiza, revierte, recupera o diagnostica Sistema Gimnasio en un puesto Windows a partir del paquete versionado (Issue #14).
.DESCRIPTION
    Estructura en el puesto (InstallRoot, con ACL NTFS restringida: propietario Administradores en todo el árbol; solo SYSTEM y
    Administradores escriben; usuarios lectura/ejecución):
      app\              versión activa (accesos directos apuntan a app\Sistema_Gimnasio.exe)
      app.anterior\     versión previa conservada para -Rollback (un nivel)
      estado\instalacion.json   versión activa/previa, respaldo previo a migración, operación en curso (journal), limpieza pendiente e historial
      estado\operacion\         manifiestos de origen y destino de la operación en curso (para saber qué versión hay realmente en 'app')
      estado\registro-puesto-<fecha>.json  registro del puesto: versión, arquitectura, driver/lector, compatibilidad y diagnóstico
      logs\             transcripción de cada ejecución
      staging\          extracción temporal del paquete (solo SYSTEM y Administradores; se limpia)

    Orden de seguridad: en instalación y actualización el paquete (.sha256 publicado + manifiesto, leído dentro del .zip sin
    extraer) se verifica ANTES de crear carpetas, cambiar ACL o recuperar automáticamente una operación pendiente.

    Journal (estado\instalacion.json -> operacionEnCurso, formatoOperacion 2): cada operación persiste su fase ANTES y DESPUÉS
    de cada paso: preparado -> migrando/restaurando_base -> base_migrada/base_restaurada -> activando_app (cada renombrado se
    registra como iniciado/hecho) -> app_activada -> confirmado (operacionEnCurso se borra en la misma escritura que fija la
    versión activa). Las carpetas sobrantes solo se borran DESPUÉS de confirmar (limpiezaPendiente).
    Recuperación (-RecoverOnly o al arrancar cualquier operación): decide por la fase registrada y por la versión real de 'app'
    (comparando sus binarios con el manifiesto de origen y de destino):
      - base ya en destino + todos los renombrados hechos + 'app' = destino  -> completa la operación hacia delante;
      - en otro caso -> deshace los renombrados en orden inverso, comprueba que 'app' es la versión de origen y, SOLO si la
        operación llegó a tocar SQL (fase posterior a 'preparado'), restaura la base desde el respaldo registrado
        (respaldoRecuperacion) o, en una instalación nueva, elimina la base creada por la operación (identidad registrada).
    Exclusión entre procesos: mutex con nombre Global\ por InstallRoot (antes de verificar el paquete) + bloqueo exclusivo de
    estado\.instalador.lock; una segunda ejecución sobre el mismo InstallRoot falla sin cambios.
    El paquete .zip se abre una sola vez (FileShare.Read) para hash publicado, manifiesto y extracción.
    Si una compensación no se completa, operacionEnCurso se conserva con fase 'compensacion_incompleta' y el detalle, y el
    instalador termina con error para reintentar con -RecoverOnly.

    Instalación nueva:   crea la base solo con -InitializeDatabase, aplica migraciones idempotentes, configura privilegios
                         mínimos (-AppSqlUser), activa app y diagnostica.
    Actualización:       exige que la cadena GymDbConnection de la app activa apunte a la MISMA instancia (@@SERVERNAME) y base que
                         -ServerInstance (también con -InitializeDatabase); conserva connectionStrings (incluso cifradas) y valida el
                         SDK antes de tocar SQL; respalda con Backup-Database.ps1 (-RequireRestrictedAcl -AllowedAclPrincipals
                         -SkipRetention) antes de migrar.
    -Rollback:           exige registro de respaldo previo de la versión activa (salvo -SkipDatabase explícito) y que la cadena de
                         la app apunte a la instancia que se va a restaurar; verifica SHA-256 completo, RESTORE HEADERONLY/VERIFYONLY
                         e identidad ANTES de actuar; si la base cambió desde la actualización, se detiene y dice qué se perdería
                         (continuar exige -ConfirmarPerdidaDatos <código mostrado>); toma respaldo de seguridad (-SkipRetention) y lo persiste antes de restaurar.
    -RecoverOnly:        recupera una operación interrumpida. Con -SkipDatabase NO limpia una operación que afecte a SQL, salvo que
                         una recuperación previa se detuviera para no perder datos: entonces la cierra sin tocar la base.
    -DiagnoseOnly:       solo verificación inicial / diagnóstico del puesto instalado (informa ERROR si hay operación pendiente).

    Ganchos de prueba (solo para el ensayo automatizado test-paquete.ps1; no los defina en un puesto real):
      GYM_INSTALL_TEST_CRASH_AT=<punto>     termina el proceso (código 99) sin limpiar tras persistir la fase <punto>
                                            (p. ej. preparado, base_migrada, app_activada) o tras el renombrado 'renombrado:<id>'.
      GYM_INSTALL_TEST_HOLD_AT=<punto>      pausa el proceso en <punto> (fase del journal o 'paquete_verificado'): crea
                                            GYM_INSTALL_TEST_HOLD_SIGNAL_FILE y espera GYM_INSTALL_TEST_HOLD_RELEASE_FILE
                                            (máx. GYM_INSTALL_TEST_HOLD_TIMEOUT_S, 300 s; al agotarse termina con código 98).
      GYM_INSTALL_TEST_FAIL_MOVE=<o>><d>;... hace fallar el renombrado de la carpeta <o> a <d> (nombres de carpeta, admite *).

    Requiere ejecutarse con una cuenta administradora del puesto y con permisos de instalación en SQL Server
    (crear base, migrar, respaldar y restaurar). La aplicación NUNCA debe operar con esa cuenta: use rl_GymAppRuntime.
.PARAMETER PackagePath
    Paquete .zip o directorio extraído. Por defecto, el paquete que contiene este script.
.PARAMETER InstallRoot
    Carpeta de instalación (por defecto "$env:ProgramFiles\SistemaGimnasio").
.PARAMETER ConfigFile
    Plantilla de entorno .psd1 (config\entorno-*.psd1). Los parámetros explícitos tienen prioridad.
.PARAMETER ServerInstance
    Instancia SQL Server (por defecto .\SQLEXPRESS01). Debe coincidir con la instancia de GymDbConnection de la app activa.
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
    No toca la base de datos (ni migraciones ni restauración). No permite recuperar una operación pendiente que afecte a SQL.
.PARAMETER SqlcmdPath
    Ruta explícita a sqlcmd.exe.
.PARAMETER Rollback
    Revierte la aplicación y la base a la versión previa conservada.
.PARAMETER ConfirmarPerdidaDatos
    Con -Rollback, código que muestra el propio instalador cuando la base cambió desde la actualización: acepta perder exactamente lo
    que se mostró. Solo vale en este puesto, para esa reversión y para el respaldo indicado; si la base vuelve a cambiar, deja de
    valer. Ese estado queda solo en el respaldo de seguridad que se toma antes de restaurar.
.PARAMETER RecoverOnly
    Ejecuta únicamente la recuperación de una operación interrumpida pendiente (operacionEnCurso).
.PARAMETER DiagnoseOnly
    Solo verificación inicial / diagnóstico del puesto instalado.
.PARAMETER Force
    Reinstala aunque la versión del paquete coincida con la activa.
.PARAMETER MigrarCadenaConexionTls
    En actualización, si la cadena GymDbConnection conservada (texto plano) apunta a una instancia de red sin
    Encrypt=True/TrustServerCertificate=False (la nueva versión la rechazaría), la reescribe con TLS en lugar de
    cancelar. Requiere certificado TLS válido en el servidor SQL (Docs/DEPLOYMENT.md §5).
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
    [string]$ConfirmarPerdidaDatos = "",
    [switch]$RecoverOnly,
    [switch]$DiagnoseOnly,
    [switch]$Force,
    [switch]$MigrarCadenaConexionTls
)

$ErrorActionPreference = "Stop"
Import-Module (Join-Path $PSScriptRoot "GymPackage.Common.psm1") -Force

$script:DatabaseName = Get-GymDatabaseName
$script:ExitCode = 0
$script:TranscriptStarted = $false
$script:TranscriptPath = ""
$script:OperationFormat = 2
$script:InstallMutex = $null
$script:InstallMutexOwned = $false
$script:LockFileStream = $null
$script:LockFilePath = ""
$script:PackageStream = $null
$script:MigrationLock = $null

function Write-Step([string]$Message) { Write-Host "`n==> $Message" -ForegroundColor Cyan }

function Get-UtcStamp { return (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ") }

function Invoke-TestCrashPoint([string]$Point) {
    # Gancho del ensayo automatizado: simula un corte (proceso terminado sin finally) tras persistir $Point.
    $want = [Environment]::GetEnvironmentVariable("GYM_INSTALL_TEST_CRASH_AT")
    if (-not [string]::IsNullOrWhiteSpace($want) -and $want.Trim().Equals($Point, [System.StringComparison]::OrdinalIgnoreCase)) {
        Write-Host "  [PRUEBA] Corte simulado en '$Point' (GYM_INSTALL_TEST_CRASH_AT); el proceso termina sin limpiar." -ForegroundColor Magenta
        [Environment]::Exit(99)
    }
}

function Invoke-TestHoldPoint([string]$Point) {
    # Gancho del ensayo automatizado: pausa en $Point para verificar exclusión entre procesos o cierre TOCTOU del ZIP.
    $want = [Environment]::GetEnvironmentVariable("GYM_INSTALL_TEST_HOLD_AT")
    if ([string]::IsNullOrWhiteSpace($want) -or -not $want.Trim().Equals($Point, [System.StringComparison]::OrdinalIgnoreCase)) { return }
    $signalFile = [Environment]::GetEnvironmentVariable("GYM_INSTALL_TEST_HOLD_SIGNAL_FILE")
    $releaseFile = [Environment]::GetEnvironmentVariable("GYM_INSTALL_TEST_HOLD_RELEASE_FILE")
    $timeoutSeconds = 300
    $rawTimeout = [Environment]::GetEnvironmentVariable("GYM_INSTALL_TEST_HOLD_TIMEOUT_S")
    if (-not [string]::IsNullOrWhiteSpace($rawTimeout)) { $timeoutSeconds = [int]$rawTimeout }
    Write-Host "  [PRUEBA] Pausa simulada en '$Point' (GYM_INSTALL_TEST_HOLD_AT)." -ForegroundColor Magenta
    if (-not [string]::IsNullOrWhiteSpace($signalFile)) {
        [System.IO.File]::WriteAllText($signalFile, "PID=$PID;POINT=$Point", (New-Object System.Text.UTF8Encoding($false)))
    }
    $deadline = (Get-Date).AddSeconds($timeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (-not [string]::IsNullOrWhiteSpace($releaseFile) -and (Test-Path -LiteralPath $releaseFile -PathType Leaf)) { return }
        Start-Sleep -Milliseconds 150
    }
    # Nunca continuar en silencio tras agotar la espera: el ensayo esperaba controlar este punto.
    Write-Host "  [PRUEBA] Pausa en '$Point' agotada ($timeoutSeconds s) sin liberación; el proceso termina sin continuar." -ForegroundColor Magenta
    [Environment]::Exit(98)
}

function Get-InstallRootLockKey([string]$InstallRootPath) {
    $norm = [System.IO.Path]::GetFullPath($InstallRootPath).TrimEnd('\', '/').ToLowerInvariant()
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = ([BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($norm))) -replace '-', '').ToLowerInvariant()
        return $hash.Substring(0, 32)
    } finally { $sha.Dispose() }
}

function Enter-InstallRootMutex([string]$InstallRootPath) {
    # Exclusión entre procesos del mismo equipo (todas las sesiones): mutex con nombre Global\ derivado de la ruta normalizada
    # de InstallRoot. Se toma ANTES de verificar el paquete, recuperar o tocar el puesto; no crea nada en disco.
    $key = Get-InstallRootLockKey -InstallRootPath $InstallRootPath
    $mutexName = "Global\SistemaGimnasio_Install_$key"
    try {
        $mutex = New-Object System.Threading.Mutex($false, $mutexName)
    } catch {
        throw "No se pudo abrir el mutex de exclusión '$mutexName' para '$InstallRootPath' (¿consola sin elevar u otra operación con otra cuenta?): $($_.Exception.Message). Operación cancelada sin cambios."
    }
    $acquired = $false
    try {
        $acquired = $mutex.WaitOne(0)
    } catch [System.Threading.AbandonedMutexException] {
        # El proceso anterior terminó sin liberar: el mutex pasa a este proceso y el journal decide la recuperación.
        $acquired = $true
    }
    if (-not $acquired) {
        $mutex.Dispose()
        throw "Ya hay otra operación de Install-Gym.ps1 en ejecución sobre '$InstallRootPath' (exclusión entre procesos: mutex '$mutexName' ocupado). Espere a que termine; operación cancelada sin cambios."
    }
    $script:InstallMutex = $mutex
    $script:InstallMutexOwned = $true
}

function Enter-InstallRootFileLock([string]$ResolvedRoot) {
    # Segunda barrera (también entre equipos o sesiones que no comparten el espacio de nombres del mutex):
    # bloqueo exclusivo (FileShare.None) de estado\.instalador.lock mientras dura la operación.
    $stateDirForLock = Join-Path $ResolvedRoot "estado"
    if (-not (Test-Path -LiteralPath $stateDirForLock)) { New-Item -ItemType Directory -Path $stateDirForLock -Force | Out-Null }
    $lockPath = Join-Path $stateDirForLock ".instalador.lock"
    try {
        $fs = New-Object System.IO.FileStream($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    } catch {
        throw "Ya hay otra operación de Install-Gym.ps1 en ejecución sobre '$ResolvedRoot' (bloqueo exclusivo de '$lockPath' ocupado): $($_.Exception.Message). Operación cancelada sin cambios."
    }
    $script:LockFileStream = $fs
    $script:LockFilePath = $lockPath
    $infoBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes("PID=$PID;UTC=$(Get-UtcStamp);USUARIO=$env:USERDOMAIN\$env:USERNAME;EQUIPO=$env:COMPUTERNAME`n")
    $fs.SetLength(0)
    $fs.Write($infoBytes, 0, $infoBytes.Length)
    $fs.Flush($true)
}

function Exit-InstallRootLock {
    if ($null -ne $script:LockFileStream) {
        try { $script:LockFileStream.Dispose() } catch { Write-Warning "No se pudo cerrar el archivo de bloqueo '$($script:LockFilePath)': $($_.Exception.Message)" }
        $script:LockFileStream = $null
        # Se borra solo si nadie lo ha reabierto entretanto (abierto por otro proceso sin FileShare.Delete, el borrado falla y se deja).
        if (-not [string]::IsNullOrWhiteSpace($script:LockFilePath)) {
            try { [System.IO.File]::Delete($script:LockFilePath) } catch { Write-Verbose "Archivo de bloqueo '$($script:LockFilePath)' en uso por otra operación; se conserva." }
        }
        $script:LockFilePath = ""
    }
    if ($null -ne $script:InstallMutex) {
        if ($script:InstallMutexOwned) {
            try { $script:InstallMutex.ReleaseMutex() } catch { Write-Warning "No se pudo liberar el mutex de instalación: $($_.Exception.Message)" }
            $script:InstallMutexOwned = $false
        }
        $script:InstallMutex.Dispose()
        $script:InstallMutex = $null
    }
}

function Move-GymDirectoryAtomic([string]$Source, [string]$Destination) {
    $rules = [Environment]::GetEnvironmentVariable("GYM_INSTALL_TEST_FAIL_MOVE")
    if (-not [string]::IsNullOrWhiteSpace($rules)) {
        $srcLeaf = Split-Path -Leaf $Source
        $dstLeaf = Split-Path -Leaf $Destination
        foreach ($rule in ($rules -split ';')) {
            $pair = $rule -split '>'
            if ($pair.Count -eq 2 -and $srcLeaf -like $pair[0].Trim() -and $dstLeaf -like $pair[1].Trim()) {
                throw (New-Object System.IO.IOException("[PRUEBA] Renombrado '$srcLeaf' -> '$dstLeaf' bloqueado por GYM_INSTALL_TEST_FAIL_MOVE."))
            }
        }
    }
    if (Test-Path -LiteralPath $Destination) {
        throw "No se puede renombrar '$Source' a '$Destination': el destino ya existe."
    }
    # [System.IO.Directory]::Move (MoveFileW): en NTFS dentro del mismo volumen es atómico; nunca copia+borra archivo a archivo.
    [System.IO.Directory]::Move($Source, $Destination)
}

function Save-JsonFile([string]$Path, $Object) {
    # Escritura duradera y atómica: archivo temporal con WriteThrough + File.Replace (ReplaceFileW). Nunca queda un
    # instante sin instalacion.json (Move-Item -Force borra el destino antes de mover y un corte lo perdería).
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $tmp = "$Path.tmp"
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes(($Object | ConvertTo-Json -Depth 16))
    $fs = New-Object System.IO.FileStream($tmp, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None, 4096, [System.IO.FileOptions]::WriteThrough)
    try {
        $fs.Write($bytes, 0, $bytes.Length)
        $fs.Flush($true)
    } finally { $fs.Dispose() }
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        [System.IO.File]::Replace($tmp, $Path, [NullString]::Value)
    } else {
        [System.IO.File]::Move($tmp, $Path)
    }
    Set-GymOwnerAdministrators -Path $Path
}

function Copy-StateFile([string]$Source, [string]$Destination) {
    Copy-Item -LiteralPath $Source -Destination $Destination -Force
    Set-GymOwnerAdministrators -Path $Destination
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
    $st = [ordered]@{}
    $st["formatoEstado"] = 2
    $st["actual"] = $null
    $st["anterior"] = $null
    $st["respaldoPrevioMigracion"] = $null
    $st["ultimoRespaldoSeguridadReversion"] = $null
    $st["operacionEnCurso"] = $null
    $st["limpiezaPendiente"] = @()
    $st["historial"] = @()
    if (-not (Test-Path -LiteralPath $StatePath -PathType Leaf)) { return $st }
    $raw = Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
    $names = @($raw.PSObject.Properties.Name)
    foreach ($k in @("actual", "anterior", "respaldoPrevioMigracion", "ultimoRespaldoSeguridadReversion", "operacionEnCurso")) {
        if ($names -contains $k) { $st[$k] = ConvertTo-OrderedMap $raw.$k }
    }
    if ($names -contains "limpiezaPendiente") { $st["limpiezaPendiente"] = @($raw.limpiezaPendiente | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ }) }
    $st["historial"] = @($raw.historial | Where-Object { $null -ne $_ } | ForEach-Object { ConvertTo-OrderedMap $_ })
    return $st
}

function Add-History($State, [string]$Action, [string]$Version, [string]$Result, [string]$Detail = "") {
    $entry = [ordered]@{}
    $entry["accion"] = $Action
    $entry["version"] = $Version
    $entry["resultado"] = $Result
    $entry["detalle"] = $Detail
    $entry["fechaUtc"] = Get-UtcStamp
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
    # SHA-256 completo calculado por este puesto + RESTORE VERIFYONLY WITH CHECKSUM y HEADERONLY leídos por el servicio SQL Server
    $shared = Confirm-GymSharedBackupFile -ServerInstance $ServerInstance -BackupFile $fullFile
    $header = $shared.Header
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
    $rec["sha256"] = $shared.Sha256
    $rec["fechaUtc"] = Get-UtcStamp
    $rec["motivo"] = $Reason
    $rec["servidorInstancia"] = $ServerInstance
    $rec["serverName"] = $header.ServerName
    $rec["databaseName"] = $header.DatabaseName
    $rec["bindingId"] = $header.BindingID
    $rec["familyGuid"] = $header.FamilyGUID
    $rec["backupSetGuid"] = $header.BackupSetGUID
    return $rec
}

function Restore-DatabaseFromBackup($State, [string]$StatePath, $Backup, [switch]$AllowNonOnlineTarget) {
    $op = $State.operacionEnCurso
    $sqlInfo = Get-GymSqlInstanceInfo -ServerInstance $ServerInstance -Database $script:DatabaseName
    $file = [string]$Backup.archivo
    try {
        Assert-GymBackupMatchesTarget -Backup $Backup -SqlInfo $sqlInfo -ServerInstance $ServerInstance -DatabaseName $script:DatabaseName -AllowNonOnlineTarget:$AllowNonOnlineTarget
        Assert-DatabaseCanBeDiscarded -State $State -StatePath $StatePath
        Invoke-TestCrashPoint "base_cerrada"
        Invoke-TestHoldPoint "base_cerrada"
        # Última comprobación del respaldo, con la base aún intacta: si ya no se puede leer, no se restaura (#83).
        [void](Invoke-GymLockedScript -Connection $script:MigrationLock -Query "RESTORE VERIFYONLY FROM DISK = N'`$(BackupFile)' WITH CHECKSUM;" -Variables @{ BackupFile = $file } -Description "Comprobación final del respaldo")
    } catch {
        # Sin respaldo utilizable, la salida es conservar la base (o la que se restaure a mano). Quien llama la reabre a la aplicación.
        if (Test-GymMigrationLock -Connection $script:MigrationLock -Database $script:DatabaseName) { $op["baseConservada"] = $true }
        throw
    }
    if ([string]::IsNullOrWhiteSpace([string]$op.marcaBase)) { $op["marcaBase"] = [Guid]::NewGuid().ToString("D") }
    $op["restauracionIniciada"] = $true
    Save-JsonFile -Path $StatePath -Object $State
    $file = [string]$Backup.archivo
    $sql = @'
SET NOCOUNT ON;
SET XACT_ABORT ON;
DECLARE @Archivo NVARCHAR(4000) = N'$(BackupFile)';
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
    RESTORE DATABASE [SistemaGimnasio] FROM DISK = @Archivo WITH REPLACE, CHECKSUM, RECOVERY, RESTRICTED_USER;
    -- La marca se escribe antes de abrir la base: lo que se registre después ya cuenta como cambio (#83).
    -- (Con el nombre en una variable: literal, SQL Server intenta abrir la base al compilar y falla si estaba en RESTORING.)
    DECLARE @enBase NVARCHAR(200) = N'[SistemaGimnasio].sys.sp_executesql';
    EXEC @enBase N'$(MarcaSql)';
    ALTER DATABASE [SistemaGimnasio] SET MULTI_USER;
    IF CAST(DATABASEPROPERTYEX(N'SistemaGimnasio', 'Status') AS NVARCHAR(64)) <> N'ONLINE'
       OR CAST(DATABASEPROPERTYEX(N'SistemaGimnasio', 'UserAccess') AS NVARCHAR(64)) <> N'MULTI_USER'
    BEGIN
        RAISERROR(N'La base [SistemaGimnasio] no quedó ONLINE y MULTI_USER tras restaurar.', 16, 1);
    END;
    PRINT N'RESTORE_DONE=OK';
END TRY
BEGIN CATCH
    DECLARE @OrigErrNum INT = ERROR_NUMBER();
    DECLARE @OrigErrMsg NVARCHAR(2048) = ERROR_MESSAGE();
    DECLARE @MultiUserErr NVARCHAR(2048) = NULL;
    IF DB_ID(N'SistemaGimnasio') IS NOT NULL
       AND CAST(DATABASEPROPERTYEX(N'SistemaGimnasio', 'Status') AS NVARCHAR(64)) = N'ONLINE'
       AND CAST(DATABASEPROPERTYEX(N'SistemaGimnasio', 'UserAccess') AS NVARCHAR(64)) <> N'MULTI_USER'
    BEGIN
        BEGIN TRY
            ALTER DATABASE [SistemaGimnasio] SET MULTI_USER;
        END TRY
        BEGIN CATCH
            SET @MultiUserErr = ERROR_MESSAGE();
            PRINT N'WARN_MULTI_USER_FAILED=' + @MultiUserErr;
        END CATCH;
    END;
    IF @MultiUserErr IS NOT NULL
    BEGIN
        DECLARE @CombinedMsg NVARCHAR(2048) = LEFT(
            N'Error en RESTORE (' + CAST(@OrigErrNum AS NVARCHAR(20)) + N'): ' + @OrigErrMsg +
            N' | Error adicional al volver a MULTI_USER: ' + @MultiUserErr,
            2047
        );
        THROW 51000, @CombinedMsg, 1;
    END;
    THROW;
END CATCH;
'@
    $lines = Invoke-GymLockedScript -Connection $script:MigrationLock -Query $sql -Variables @{ BackupFile = $file; MarcaSql = (Get-GymDatabaseMarkSql -Marker $op.marcaBase).Replace("'", "''") } -Description "Restauración de [$($script:DatabaseName)]"
    if (-not ($lines | Where-Object { $_ -match '^\s*RESTORE_DONE=OK\s*$' })) { throw "La restauración no confirmó RESTORE_DONE=OK." }
    $op["accesoRestringido"] = $false
    $op["cerradaAlMigrar"] = $false
    Write-Host "  [OK] Base [$($script:DatabaseName)] restaurada (ONLINE/MULTI_USER) desde $file" -ForegroundColor Green
}

function Get-DiscardBlocker($Op, [string]$FamilyGuid) {
    # Motivo para no restaurar ni eliminar la base, o "" si consta que nadie la cambió desde que la operación la marcó (#83).
    # Ante cualquier error de lectura (permisos, base no disponible) no se puede comprobar, y eso también es un motivo.
    $isNew = [bool]$Op.baseNueva
    try {
        $info = Get-GymSqlInstanceInfo -ServerInstance $ServerInstance -Database $script:DatabaseName
        if ($info.DatabaseExists -and -not ($info.DatabaseStatus -eq "RESTORING" -and [bool]$Op.restauracionIniciada)) {
            if ($info.DatabaseStatus -ne "ONLINE") { return "no se puede comprobar si otro puesto la cambió: está en estado '$($info.DatabaseStatus)'" }
            # Las migraciones propias pueden modificar filas. Eso solo se admite si la base sigue cerrada desde antes de aplicarlas; una
            # vez abierta a la aplicación, cualquier diferencia cuenta.
            if ([bool]$Op.cerradaAlMigrar -and $info.UserAccess -ne "RESTRICTED_USER") { $Op["cerradaAlMigrar"] = $false }
            $changes = Get-GymDatabaseChanges -Connection $script:MigrationLock -Database $script:DatabaseName -Marker ([string]$Op.marcaBase) -Level ([string]$Op.nivelDestino) -NewDatabase:$isNew -RowsOnly:([bool]$Op.cerradaAlMigrar)
            if ($changes.Count -gt 0) { return ($changes -join "; ") }
        }
        # Al revertir, el respaldo de seguridad acaba de tomarse y la marca basta; el historial solo cuenta al compensar.
        if ([string]$Op.tipo -eq "reversion" -and -not [bool]$Op.restauracionIniciada) { return "" }
        if ($isNew) {
            return (Get-GymLaterDatabaseActivity -Connection $script:MigrationLock -Database $script:DatabaseName -FamilyGuid $FamilyGuid)
        }
        $own = @(); if ($null -ne $Op.respaldoObjetivo) { $own += [string]$Op.respaldoObjetivo.backupSetGuid }
        return (Get-GymLaterDatabaseActivity -Connection $script:MigrationLock -Database $script:DatabaseName -BackupSetGuid ([string]$Op.respaldoRecuperacion.backupSetGuid) -OwnBackupSetGuid $own)
    } catch {
        if (-not (Test-GymMigrationLock -Connection $script:MigrationLock -Database $script:DatabaseName)) { throw }
        return "no se puede comprobar si otro puesto la cambió: $($_.Exception.Message)"
    }
}

function Get-OperationFamilyGuid($State) {
    # family_guid de la base de la operación. Las iniciadas antes de #111 no lo anotan: vale el de su respaldo, tomado de esa misma base.
    $op = $State.operacionEnCurso
    $known = @([string]$op.familyGuid, [string]$op.baseCreadaIdentidad.familyGuid, [string]$op.respaldoRecuperacion.familyGuid)
    if ([string]$op.tipo -eq "reversion") { $known += [string]$State.respaldoPrevioMigracion.familyGuid }
    return "$(@($known | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) | Select-Object -First 1)"
}

function Get-OperationTargetMismatch($State, $Info) {
    # "" si $Info (Get-GymSqlInstanceInfo) es la instancia y la base de la operación; si no, el motivo para no tocarla (#111).
    $op = $State.operacionEnCurso
    if (-not ([string]$Info.ServerName).Equals([string]$op.serverName, [System.StringComparison]::OrdinalIgnoreCase)) {
        return "la instancia conectada es '$($Info.ServerName)' y la operación se hizo en '$($op.serverName)' (-ServerInstance '$($op.servidorSql)')"
    }
    # Sin base, o sin estar ONLINE, no hay identidad que leer; Set-DatabaseAccess tampoco la modifica en ese caso.
    if ([string]$Info.DatabaseStatus -ne "ONLINE") { return "" }
    $expected = Get-OperationFamilyGuid -State $State
    if ([string]::IsNullOrWhiteSpace($expected) -or [string]::IsNullOrWhiteSpace([string]$Info.FamilyGuid)) {
        return "no se puede comprobar que sea la base de la operación (family_guid registrado: '$expected'; leído: '$($Info.FamilyGuid)') $($Info.IdentityError)".TrimEnd()
    }
    if (-not $expected.Equals([string]$Info.FamilyGuid, [System.StringComparison]::OrdinalIgnoreCase)) {
        return "es otra base: su family_guid es '$($Info.FamilyGuid)' y el de la base de la operación es '$expected'"
    }
    return ""
}

function Set-DatabaseAccess($State, [string]$StatePath, [ValidateSet("RESTRICTED_USER", "MULTI_USER")][string]$Access) {
    # RESTRICTED_USER deja fuera a la aplicación (rl_GymAppRuntime) entre la comprobación y el RESTORE o DROP. El journal lo anota
    # antes, para que un corte no deje la base cerrada sin que conste. Es el único camino que cambia el acceso fuera del RESTORE y del
    # DROP, y nunca lo hace sin comprobar que la instancia y la base son las de la operación (#111): el mismo lote lee la identidad y,
    # solo si coincide, hace el ALTER. Queda la ventana de un renombrado manual entre esas dos sentencias, que se acepta.
    $op = $State.operacionEnCurso
    $wasRestricted = [bool]$op.accesoRestringido
    if ($Access -eq "RESTRICTED_USER") { $op["accesoRestringido"] = $true; Save-JsonFile -Path $StatePath -Object $State }
    $db = $script:DatabaseName
    $expectedServer = ([string]$op.serverName).Replace("'", "''")
    $expectedFamily = (Get-OperationFamilyGuid -State $State).Replace("'", "''")
    $sql = @"
SET NOCOUNT ON;
DECLARE @estado NVARCHAR(64) = ISNULL(CAST(DATABASEPROPERTYEX(N'$db', 'Status') AS NVARCHAR(64)), N''), @familia NVARCHAR(64);
IF @estado = N'ONLINE'
BEGIN
    SELECT @familia = CAST(family_guid AS NVARCHAR(64)) FROM sys.database_recovery_status WHERE database_id = DB_ID(N'$db');
    -- Cerrada por AUTO_CLOSE da NULL desde master: se lee dentro de la base, lo que la abre.
    DECLARE @enBase NVARCHAR(200) = N'[$db].sys.sp_executesql';
    IF @familia IS NULL EXEC @enBase N'SELECT @f = CAST(family_guid AS NVARCHAR(64)) FROM sys.database_recovery_status WHERE database_id = DB_ID();', N'@f NVARCHAR(64) OUTPUT', @f = @familia OUTPUT;
END;
IF @estado = N'ONLINE' AND UPPER(ISNULL(@@SERVERNAME, N'')) = UPPER(N'$expectedServer') AND UPPER(@familia) = UPPER(N'$expectedFamily')
BEGIN
    IF ISNULL(CAST(DATABASEPROPERTYEX(N'$db', 'UserAccess') AS NVARCHAR(64)), N'') <> N'$Access' ALTER DATABASE [$db] SET $Access WITH ROLLBACK IMMEDIATE;
    PRINT N'GYM_ACCESO=OK';
END;
PRINT N'GYM_BASE=' + ISNULL(@@SERVERNAME, N'') + N'|' + @estado + N'|' + ISNULL(@familia, N'');
"@
    $out = Invoke-GymLockedScript -Connection $script:MigrationLock -Query $sql -Description "Acceso $Access a la base [$db]"
    $read = [regex]::Match([string](@($out | Where-Object { $_ -match '^GYM_BASE=' }) | Select-Object -Last 1), '^GYM_BASE=(.*)\|(\w*)\|(.*)$')
    $status = $read.Groups[2].Value
    if ($out -notcontains "GYM_ACCESO=OK") {
        $mismatch = Get-OperationTargetMismatch -State $State -Info ([PSCustomObject]@{ ServerName = $read.Groups[1].Value; DatabaseStatus = $status; FamilyGuid = $read.Groups[3].Value; IdentityError = "" })
        if ([string]::IsNullOrWhiteSpace($mismatch) -and (-not $read.Success -or $status -eq "ONLINE")) { $mismatch = "no se pudo confirmar que sea la base de la operación" }
        if (-not [string]::IsNullOrWhiteSpace($mismatch)) {
            if ($Access -eq "RESTRICTED_USER") { $op["accesoRestringido"] = $wasRestricted; Save-JsonFile -Path $StatePath -Object $State }
            throw "No se cambió el acceso de la base [$db] en '$ServerInstance': $mismatch"
        }
        # Una base que no está ONLINE, o que no se encuentra (estado vacío: renombrada, separada o eliminada), no se puede reabrir: la marca
        # de acceso cerrado se conserva hasta que conste abierta.
        if ($Access -eq "MULTI_USER") { throw "la base [$db] está en estado '$status'" }
    }
    if ($Access -eq "MULTI_USER") { $op["accesoRestringido"] = $false; $op["cerradaAlMigrar"] = $false; Save-JsonFile -Path $StatePath -Object $State }
}

function Get-DatabaseStateAdvice($Op, [string]$Status) {
    # Siguiente paso con la base sin ONLINE. Su identidad no se puede leer, así que el comando solo la pone en línea: abrirla le toca a
    # -RecoverOnly, que antes comprueba que es la de la operación (#111).
    $retry = if ($SkipDatabase) { "Install-Gym.ps1 -RecoverOnly -SkipDatabase" } else { "Install-Gym.ps1 -RecoverOnly" }
    $db = $script:DatabaseName
    if ($Status -eq "") {
        # Ni -RecoverOnly restaura siempre el respaldo (puede completar hacia delante, o no haber llegado a tocar la base), ni ese respaldo
        # vale para las dos versiones. Solo es seguro que cierra al deshacer una base creada por la operación: no hay nada que restaurar.
        $gone = ""
        if ($SkipDatabase -and ([string]$Op.fase -in @("compensando", "compensacion_incompleta")) -and (Test-OperationTouchedSql $Op) -and $null -eq $Op.respaldoRecuperacion -and [bool]$Op.baseNueva) {
            $gone = " Solo si de verdad ya no existe, repita Install-Gym.ps1 -RecoverOnly sin -SkipDatabase: la creó esta operación y la da por eliminada."
        } elseif ($SkipDatabase) {
            $own = if ($null -ne $Op.respaldoRecuperacion) { " ('$($Op.respaldoRecuperacion.archivo)' guarda su estado anterior a esta operación)" } else { "" }
            $gone = " Solo si de verdad ya no existe, restaure a mano, con ese nombre, un respaldo de esta misma base (no de una creada de nuevo, aunque se llame igual: se rechaza) que corresponda a la versión que haya ahora en 'app'$own y repita ese mismo comando."
        }
        return " No se encuentra la base [$db] en '$ServerInstance' y no se da por reabierta: pudieron renombrarla, separarla o eliminarla. Localícela, devuélvale su nombre y repita $retry.$gone"
    }
    if ($Status -ne "OFFLINE") { return " La base [$db] está en estado '$Status' y no se da por reabierta: cuando esté ONLINE, repita $retry." }
    return " La base [$db] está OFFLINE y no se da por reabierta. Compruebe primero que es la base correcta: así no se puede leer su identidad. Después póngala en línea con: sqlcmd -S `"$ServerInstance`" -E -b -Q `"ALTER DATABASE [$db] SET ONLINE;`" y repita $retry, que comprueba su identidad y la reabre."
}

function Open-DatabaseAfterStop($State, [string]$StatePath) {
    # Toda parada que conserva la base la devuelve a MULTI_USER si la operación la cerró (#83). Devuelve "" o, si no se pudo, el aviso
    # con el comando exacto. El journal sigue anotando que está cerrada, y la siguiente recuperación lo reintenta.
    $op = $State.operacionEnCurso
    if (-not ([bool]$op.accesoRestringido -or [bool]$op.restauracionIniciada)) { return "" }
    try {
        Enter-MigrationLock
        Set-DatabaseAccess -State $State -StatePath $StatePath -Access "MULTI_USER"
        return ""
    } catch {
        $why = $_.Exception.Message
        if ($why -match 'Otro puesto est') { return " La base puede seguir cerrada a la aplicación hasta que termine el otro puesto; repita entonces Install-Gym.ps1 -RecoverOnly." }
        # Si no consta que sea la base de la operación, no se da ningún comando que la modifique.
        if ($why -match 'No se cambi. el acceso') { return " $why." }
        if ($why -match "^la base \[.*\] está en estado '(\w*)'$") { return (Get-DatabaseStateAdvice -Op $op -Status $Matches[1]) }
        return " ATENCIÓN: la base pudo quedar cerrada a la aplicación (RESTRICTED_USER) y no se pudo reabrir ($why). Compruebe que es la base de esta operación y ábrala con: sqlcmd -S `"$ServerInstance`" -E -b -Q `"ALTER DATABASE [$($script:DatabaseName)] SET MULTI_USER WITH ROLLBACK IMMEDIATE;`""
    }
}

function Assert-OperationDatabaseReady($State, [string]$StatePath) {
    # Antes de dar por completada una operación interrumpida: su base debe estar ONLINE, abierta a la aplicación y ser la suya (#111).
    $op = $State.operacionEnCurso
    $db = $script:DatabaseName
    $info = Get-GymSqlInstanceInfo -ServerInstance $ServerInstance -Database $db
    $why = Get-OperationTargetMismatch -State $State -Info $info
    if (-not [string]::IsNullOrWhiteSpace($why)) { $why = " En '$ServerInstance', $why. Compruebe la base y repita Install-Gym.ps1 -RecoverOnly." }
    elseif ($info.DatabaseStatus -ne "ONLINE") { $why = Get-DatabaseStateAdvice -Op $op -Status $info.DatabaseStatus }
    elseif ($info.UserAccess -ne "MULTI_USER") {
        $why = if ([bool]$op.accesoRestringido -or [bool]$op.restauracionIniciada) { Open-DatabaseAfterStop -State $State -StatePath $StatePath }
            else { " La base [$db] está en $($info.UserAccess) y no la cerró esta operación: puede estar usándola otro puesto o alguien en mantenimiento. Cuando termine y vuelva a MULTI_USER, repita Install-Gym.ps1 -RecoverOnly." }
    }
    if (-not [string]::IsNullOrWhiteSpace($why)) {
        throw "La operación pendiente ($($op.tipo), fase '$($op.fase)') no se da por completada y se conserva en estado\instalacion.json.$why"
    }
}

function Close-DatabaseForMigration($State, [string]$StatePath) {
    # La base se cierra a la aplicación mientras se migra: así toda modificación de ese rato es de la propia operación. Lo registrado
    # desde la marca no está en el respaldo; si lo hay, se cancela antes de cambiar nada.
    $op = $State.operacionEnCurso
    Set-DatabaseAccess -State $State -StatePath $StatePath -Access "RESTRICTED_USER"
    $changes = Get-GymDatabaseChanges -Connection $script:MigrationLock -Database $script:DatabaseName -Marker ([string]$op.marcaBase)
    if ($changes.Count -gt 0) {
        throw "La base [$($script:DatabaseName)] cambió mientras se respaldaba y esos cambios no están en el respaldo: $($changes -join '; '). Cierre la aplicación en todos los puestos y repita la instalación"
    }
    $op["cerradaAlMigrar"] = $true
}

function Assert-DatabaseCanBeDiscarded($State, [string]$StatePath, [string]$FamilyGuid = "") {
    # #83: antes de restaurar encima o eliminar. Se comprueba dos veces: la primera sin molestar a nadie; la segunda, con la base ya
    # cerrada a la aplicación, cubre lo registrado entretanto. Si pasa, la base queda en RESTRICTED_USER para quien la descarta.
    $op = $State.operacionEnCurso
    $motivo = Get-DiscardBlocker -Op $op -FamilyGuid $FamilyGuid
    if ([string]::IsNullOrWhiteSpace($motivo)) {
        Set-DatabaseAccess -State $State -StatePath $StatePath -Access "RESTRICTED_USER"
        $motivo = Get-DiscardBlocker -Op $op -FamilyGuid $FamilyGuid
        if ([string]::IsNullOrWhiteSpace($motivo)) { return }
    }
    $aviso = Open-DatabaseAfterStop -State $State -StatePath $StatePath
    if ([string]$op.tipo -eq "reversion" -and -not [bool]$op.restauracionIniciada) {
        throw "La base [$($script:DatabaseName)] no se restaura, para no perder datos registrados después del respaldo de seguridad: $motivo. La base no se modificó. Cierre la aplicación en todos los puestos y repita la reversión.$aviso"
    }
    $op["baseConservada"] = $true # permite cerrar la operación con -RecoverOnly -SkipDatabase
    $volver = if ($null -ne $op.respaldoRecuperacion) { "restaure a mano '$($op.respaldoRecuperacion.archivo)'" } else { "elimine la base a mano" }
    throw "La base [$($script:DatabaseName)] no se restaura ni se elimina, para no perder datos: $motivo. Compruebe qué versión usan los demás puestos. Para conservar la base como está (lo habitual), cierre esta operación con Install-Gym.ps1 -RecoverOnly -SkipDatabase y después instale en este puesto un paquete igual o más reciente que el de los demás. Solo si hay que volver atrás, cierre la aplicación en todos los puestos, respalde la base y $volver antes de ese cierre.$aviso"
}

function Get-RollbackScope([string]$FromVersion, [string]$ToVersion, $Backup, [string]$InstallRootPath) {
    # Lo que autoriza -ConfirmarPerdidaDatos además del contenido de la base: esta reversión, este respaldo y este puesto (#111). La
    # operación se identifica por la marca de la actualización que se revierte, que no cambia entre mostrar el código y usarlo.
    return @("reversion", $FromVersion, $ToVersion, [string]$Backup.marca, [string]$Backup.backupSetGuid, [string]$Backup.sha256, [string]$env:COMPUTERNAME, (Get-InstallRootLockKey $InstallRootPath))
}

function Assert-AppConnectionMatchesTarget([string]$AppDir, $SqlInfo, [string]$Operation, [switch]$AllowMissingDatabase) {
    # La aplicación y la operación SQL (migración, inicialización o restauración) deben apuntar a la MISMA instancia y base.
    foreach ($cfgName in @("Sistema_Gimnasio.exe.config", "BiometricApp.exe.config")) {
        $cfgPath = Join-Path $AppDir $cfgName
        if (-not (Test-Path -LiteralPath $cfgPath -PathType Leaf)) {
            if ($cfgName -ieq "Sistema_Gimnasio.exe.config") {
                throw "No existe $cfgPath en la instalación activa; no se puede verificar que la aplicación apunte a la instancia de la $Operation."
            }
            continue
        }
        $eff = Get-GymEffectiveConnectionString -ConfigPath $cfgPath
        if ($eff.IsEncrypted -and -not $eff.DecryptionSucceeded) {
            throw "La sección connectionStrings de '$cfgName' está cifrada ($($eff.ProtectionProvider)) y no se pudo descifrar en este contexto para verificar que apunta a la misma instancia/base ($($eff.ErrorMessage))."
        }
        if (-not $eff.Exists -or [string]::IsNullOrWhiteSpace($eff.ConnectionString)) {
            throw "No existe la cadena GymDbConnection en '$cfgPath'; $Operation cancelada sin cambios."
        }
        $builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($eff.ConnectionString)
        $cfgDb = [string]$builder.InitialCatalog
        if ([string]::IsNullOrWhiteSpace($cfgDb) -or -not $cfgDb.Equals($script:DatabaseName, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "La cadena GymDbConnection en '$cfgName' apunta a la base '$cfgDb', distinta de '$($script:DatabaseName)'. $Operation cancelada sin cambios."
        }
        try {
            $appTarget = Get-GymSqlTargetFromConnectionString -ConnectionString $eff.ConnectionString -ConnectToMaster:$AllowMissingDatabase
        } catch {
            throw "No se pudo conectar con la cadena GymDbConnection de '$cfgName' (Data Source='$($builder.DataSource)') para verificar que coincide con la instancia destino '$ServerInstance' ($($SqlInfo.ServerName)): $($_.Exception.Message). $Operation cancelada sin cambios."
        }
        if (-not $AllowMissingDatabase -and -not $appTarget.DatabaseName.Equals($script:DatabaseName, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "La cadena GymDbConnection de '$cfgName' se conectó a la base '$($appTarget.DatabaseName)' y no a '$($script:DatabaseName)'. $Operation cancelada sin cambios."
        }
        if (-not $appTarget.ServerName.Equals([string]$SqlInfo.ServerName, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "La cadena GymDbConnection de '$cfgName' apunta a la instancia '$($appTarget.ServerName)', distinta de la instancia destino '$($SqlInfo.ServerName)' (-ServerInstance $ServerInstance); la aplicación y la base deben estar en la misma instancia. $Operation cancelada sin cambios."
        }
        if (-not $AllowMissingDatabase -and -not [string]::IsNullOrWhiteSpace($appTarget.FamilyGuid) -and -not [string]::IsNullOrWhiteSpace($SqlInfo.FamilyGuid) -and ($appTarget.FamilyGuid -ne $SqlInfo.FamilyGuid)) {
            throw "La base a la que apunta '$cfgName' (FamilyGUID $($appTarget.FamilyGuid)) difiere de la base destino ($($SqlInfo.FamilyGuid)). $Operation cancelada sin cambios."
        }
    }
    if ($AllowMissingDatabase) {
        Write-Host "  [OK] Cadena GymDbConnection alineada con la instancia [$($SqlInfo.ServerName)] (verificada vía master; base [$($script:DatabaseName)] pendiente de crear con -InitializeDatabase)." -ForegroundColor Green
    } else {
        Write-Host "  [OK] Cadena GymDbConnection alineada con la instancia [$($SqlInfo.ServerName)] y base [$($script:DatabaseName)] de la $Operation." -ForegroundColor Green
    }
}

function Assert-MigratedTlsConnection([string]$NewAppDir, [string[]]$ConfigNames, $SqlInfo, [switch]$AllowMissingDatabase) {
    # #47: con -MigrarCadenaConexionTls se prueba la cadena CANDIDATA efectiva (la que quedó escrita en app.nueva, con
    # Encrypt=True;TrustServerCertificate=False y validación real del certificado) ANTES de crear el journal, migrar o
    # activar la versión. Probar la cadena antigua (sin TLS) no demuestra que el certificado coincida con el servidor.
    foreach ($cfgName in $ConfigNames) {
        $cfgPath = Join-Path $NewAppDir $cfgName
        $eff = Get-GymEffectiveConnectionString -ConfigPath $cfgPath
        if (-not $eff.Exists -or [string]::IsNullOrWhiteSpace($eff.ConnectionString)) {
            throw "La cadena GymDbConnection migrada a TLS no está en '$cfgName' de la nueva versión. Actualización cancelada sin cambios."
        }
        $builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($eff.ConnectionString)
        if (-not $builder.Encrypt -or $builder.TrustServerCertificate) {
            throw "La cadena GymDbConnection migrada en '$cfgName' no exige TLS con certificado verificado (Encrypt=True;TrustServerCertificate=False). Actualización cancelada sin cambios."
        }
        $redactada = Get-GymRedactedConnectionString -ConnectionString $eff.ConnectionString
        Write-Host "  Verificando la conexión con la cadena migrada de '$cfgName' (TLS, certificado verificado): $redactada"
        try {
            if ($null -ne $SqlInfo) {
                # Misma comprobación que la cadena conservada (instancia, base y FamilyGUID), ahora con la cadena candidata.
                $sqlTarget = Get-GymSqlTargetFromConnectionString -ConnectionString $eff.ConnectionString -ConnectToMaster:$AllowMissingDatabase
                if (-not $sqlTarget.ServerName.Equals([string]$SqlInfo.ServerName, [System.StringComparison]::OrdinalIgnoreCase)) {
                    throw "se conectó a la instancia '$($sqlTarget.ServerName)', distinta de la instancia destino '$($SqlInfo.ServerName)'"
                }
                if (-not $AllowMissingDatabase -and -not $sqlTarget.DatabaseName.Equals($script:DatabaseName, [System.StringComparison]::OrdinalIgnoreCase)) {
                    throw "se conectó a la base '$($sqlTarget.DatabaseName)' y no a '$($script:DatabaseName)'"
                }
                if (-not $AllowMissingDatabase -and -not [string]::IsNullOrWhiteSpace($sqlTarget.FamilyGuid) -and -not [string]::IsNullOrWhiteSpace($SqlInfo.FamilyGuid) -and ($sqlTarget.FamilyGuid -ne $SqlInfo.FamilyGuid)) {
                    throw "la base (FamilyGUID $($sqlTarget.FamilyGuid)) difiere de la base destino ($($SqlInfo.FamilyGuid))"
                }
            } else {
                # -SkipDatabase: no hay instancia destino que comparar, pero la versión que se activa debe poder conectar.
                [void](Get-GymSqlTargetFromConnectionString -ConnectionString $eff.ConnectionString)
            }
        } catch {
            throw "La cadena GymDbConnection migrada a TLS por -MigrarCadenaConexionTls en '$cfgName' no es utilizable: $($_.Exception.Message). Compruebe que el certificado TLS del servidor es de confianza y coincide con el nombre de Data Source='$($builder.DataSource)'. Actualización cancelada sin cambios (aplicación, base y configuración intactas)."
        }
        Write-Host "  [OK] Cadena migrada de '$cfgName' verificada con TLS y certificado validado." -ForegroundColor Green
    }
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
        [void](Invoke-GymLockedScript -Connection $script:MigrationLock -Database $script:DatabaseName -InputFile $m.FullName -Description "Migración $($m.Name)")
        $applied += $m.Name
    }
    Set-GymDatabaseMigrationNumber -SqlcmdExe $script:SqlcmdExe -ServerInstance $ServerInstance -Database $script:DatabaseName -Number (Get-GymPackageMigrationNumber -MigrationsDirectory $migDir) -LockConnection $script:MigrationLock
    return $applied
}

function Enter-MigrationLock {
    # Se mantiene hasta que termina el proceso (o su conexión): cubre comprobación, respaldo, migración y compensación.
    # Todo lo que cambia la base va por esta conexión (Invoke-GymLockedScript). Si se pierde, solo la compensación vuelve a tomarlo
    # (aquí) y comprueba antes si otro puesto cambió la base entretanto (#83).
    if (Test-GymMigrationLock -Connection $script:MigrationLock -Database $script:DatabaseName) { return }
    Exit-MigrationLock
    $script:MigrationLock = Enter-GymMigrationLock -ServerInstance $ServerInstance -Database $script:DatabaseName
}

function Exit-MigrationLock {
    if ($null -ne $script:MigrationLock) { try { $script:MigrationLock.Dispose() } catch { Write-Warning "No se pudo cerrar el bloqueo de migración: $($_.Exception.Message)" } }
    $script:MigrationLock = $null
}

function Set-OperationMark($Op) {
    # Antes del respaldo de la operación: así cuenta como cambio cualquier cosa registrada desde ese respaldo.
    [void](Invoke-GymLockedScript -Connection $script:MigrationLock -Database $script:DatabaseName -Query (Get-GymDatabaseMarkSql -Marker $Op.marcaBase) -Description "Marca de la operación en la base")
}

function Assert-MigrationLockHeld {
    if (-not (Test-GymMigrationLock -Connection $script:MigrationLock -Database $script:DatabaseName)) {
        throw "Se perdió el bloqueo de migración de la base (conexión con '$ServerInstance' interrumpida). Operación cancelada sin cambios en la base; vuelva a intentarlo."
    }
}

function Assert-PackageMigrationsNotOlder([string]$PackageRoot) {
    # Las migraciones se reejecutan completas en cada instalación: las de un paquete anterior a la base reinstalarían versiones
    # antiguas de sus procedimientos (#69: la 007 anterior a la 010 aceptaba un operador sin sesión).
    $packageNumber = Get-GymPackageMigrationNumber -MigrationsDirectory (Join-Path $PackageRoot "database\migrations")
    $databaseNumber = Get-GymDatabaseMigrationNumber -SqlcmdExe $script:SqlcmdExe -ServerInstance $ServerInstance -Database $script:DatabaseName
    if ($packageNumber -lt $databaseNumber) {
        throw ("El paquete es anterior a la base [{0}]: llega hasta la migración {1:000} y la base ya tiene la {2:000}. Aplicarlo devolvería procedimientos antiguos. Instale un paquete igual o más reciente, o use -Rollback para volver a la versión previa con su respaldo. Operación cancelada sin cambios." -f $script:DatabaseName, $packageNumber, $databaseNumber)
    }
    Write-Host ("  [OK] Migraciones del paquete ({0:000}) no anteriores a las de la base ({1:000})" -f $packageNumber, $databaseNumber) -ForegroundColor Green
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
    if (-not $DiagnoseOnly) {
        # Revalida DACL y propietario (Administradores) de todo lo creado en esta ejecución antes de diagnosticar.
        try {
            [void](Set-GymInstallRootAcl -InstallRoot $InstallRootPath)
        } catch {
            Write-Warning "No se pudo reasegurar la ACL de '$InstallRootPath' antes del diagnóstico (el diagnóstico lo marcará como ERROR): $($_.Exception.Message)"
        }
    }
    $diag = Invoke-GymDiagnostics -AppDirectory $AppDir -Manifest $Manifest -SkipDatabase:$SkipDatabase -InstallState $State -InstallRootForAclCheck $InstallRootPath
    $diag["accion"] = $Action
    $diag["rutaInstalacion"] = $AppDir
    $diag["huellaAplicacion"] = Get-AppFingerprint -AppDir $AppDir
    Write-GymDiagnosticsSummary -Diagnostics $diag
    $stamp = (Get-Date).ToUniversalTime().ToString("yyyyMMdd_HHmmss_fff")
    $recordPath = Join-Path $script:StateDir "registro-puesto-$stamp.json"
    Save-JsonFile -Path $recordPath -Object $diag
    Write-Host "  Registro del puesto: $recordPath"
    return $diag
}

function Read-ManifestFile([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
}

# ===================== Journal de operaciones (formatoOperacion 2) =====================

function Save-OperationPhase($State, [string]$StatePath, [string]$Phase, [string]$Detail = "") {
    $op = $State.operacionEnCurso
    if ($null -eq $op) { throw "No hay operación en curso a la que asignar la fase '$Phase'." }
    $op["fase"] = $Phase
    $entry = [ordered]@{}
    $entry["fase"] = $Phase
    $entry["fechaUtc"] = Get-UtcStamp
    if (-not [string]::IsNullOrWhiteSpace($Detail)) { $entry["detalle"] = $Detail }
    $op["historialFases"] = @($op["historialFases"]) + @($entry)
    Save-JsonFile -Path $StatePath -Object $State
    Write-Host "  [journal] fase '$Phase' persistida." -ForegroundColor DarkCyan
    Invoke-TestCrashPoint $Phase
    Invoke-TestHoldPoint $Phase
}

function Get-OperationSqlPhase($Op) {
    # Fase que decide si la base llegó a tocarse: la registrada al empezar a compensar (si la hay) o la actual.
    if ($Op.Contains("faseAlCompensar") -and -not [string]::IsNullOrWhiteSpace([string]$Op.faseAlCompensar)) { return [string]$Op.faseAlCompensar }
    return [string]$Op.fase
}

function Test-OperationTouchedSql($Op) {
    # Una reversión solo cambia la base con su RESTORE, que se anota justo antes de lanzarlo (journals con marca, #83).
    if ([string]$Op.tipo -eq "reversion" -and $Op.Contains("marcaBase")) { return [bool]$Op.restauracionIniciada }
    # 'nueva' y 'preparado' se persisten ANTES de cualquier cambio en SQL (el respaldo previo es COPY de lectura):
    # si la operación no pasó de ahí, la base no se modificó y NO debe restaurarse (perdería cobros registrados después).
    if (-not [bool]$Op.afectaSql) { return $false }
    return -not ((Get-OperationSqlPhase $Op) -in @("nueva", "preparado"))
}

function Get-CreatedDatabaseProbe([string]$Name) {
    # Estado de una base candidata: existencia, marcador propio (propiedad extendida) e identidad, leídos por database_id.
    $db = $Name.Replace("]", "]]")
    $nameLit = $Name.Replace("'", "''")
    $q = @"
SET NOCOUNT ON;
DECLARE @id INT = DB_ID(N'$nameLit');
IF @id IS NULL BEGIN PRINT N'GYM_PROBE=ABSENT'; RETURN; END;
DECLARE @mk NVARCHAR(200) = NULL;
BEGIN TRY
    EXEC sp_executesql N'SELECT @mk = CAST(value AS NVARCHAR(200)) FROM [$db].sys.extended_properties WHERE class = 0 AND name = N''GymInstalacionOperacion'';', N'@mk NVARCHAR(200) OUTPUT', @mk = @mk OUTPUT;
END TRY
BEGIN CATCH
    SET @mk = N'ERROR:' + ERROR_MESSAGE();
END CATCH;
SELECT N'GYM_PROBE=' + ISNULL(@mk, N'') + N'|' + ISNULL(LOWER(CAST(rs.family_guid AS NVARCHAR(64))), N'') + N'|' + ISNULL(LOWER(CAST(rs.database_guid AS NVARCHAR(64))), N'') + N'|' + CONVERT(NVARCHAR(30), d.create_date, 126)
FROM sys.databases d LEFT JOIN sys.database_recovery_status rs ON rs.database_id = d.database_id WHERE d.database_id = @id;
"@
    $out = Invoke-GymSqlcmd -SqlcmdExe $script:SqlcmdExe -ServerInstance $ServerInstance -Database "master" -Query $q -Description "Comprobación de la base [$Name]"
    $line = @($out) | Where-Object { $_ -match '^\s*GYM_PROBE=' } | Select-Object -Last 1
    if (-not $line) { throw "No se pudo comprobar la base [$Name]." }
    $val = ([regex]::Match($line, '^\s*GYM_PROBE=(.*)$').Groups[1].Value).Trim()
    if ($val -eq "ABSENT") { return [PSCustomObject]@{ Exists = $false; Marker = ""; FamilyGuid = ""; DatabaseGuid = ""; CreateDate = "" } }
    $parts = $val.Split('|')
    return [PSCustomObject]@{ Exists = $true; Marker = $parts[0]; FamilyGuid = $parts[1]; DatabaseGuid = $parts[2]; CreateDate = $parts[3] }
}

function Remove-OperationCreatedDatabase($State, [string]$StatePath) {
    # Compensación de una instalación nueva con -InitializeDatabase: elimina SOLO la base creada por esta operación, que se
    # reconoce por su MARCADOR (propiedad extendida GymInstalacionOperacion = GUID del journal) y su identidad registrada.
    # Una base sin ese marcador nunca se borra.
    $Op = $State.operacionEnCurso
    $db = $script:DatabaseName
    if (-not $Op.Contains("creacionBase")) {
        $info = Get-GymSqlInstanceInfo -ServerInstance $ServerInstance -Database $db
        if (-not $info.DatabaseExists) {
            Write-Host "  La base [$db] no existe en '$ServerInstance'; no hay base creada que eliminar." -ForegroundColor DarkGray
            return
        }
        # Journal de formato anterior (#38): no registraba si el CREATE DATABASE llegó a ejecutarse ni la identidad de la base.
        # Se conserva su comportamiento: no se borra ni se da por ajena; el journal queda abierto con la instrucción.
        throw "La operación pendiente es de un formato de journal anterior (sin registro de creación de base) y la base [$db] existe en '$ServerInstance' (fase '$(Get-OperationSqlPhase $Op)'): pudo crearla esta instalación y quedar a medias. No se elimina automáticamente. Compruébela, elimínela manualmente (DROP DATABASE [$db]) si procede y repita con Install-Gym.ps1 -RecoverOnly."
    }
    $estado = [string]$Op.creacionBase
    if ($estado -eq "no_iniciada") {
        Write-Host "  Esta operación no llegó a crear la base [$db]; no se modifica ninguna base." -ForegroundColor DarkGray
        return
    }
    $tmpName = [string]$Op.baseNombreTemporal
    $marker = ([string]$Op.baseMarcador).ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($tmpName) -or $marker -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') {
        throw "El journal no registra el nombre temporal ni el marcador de la base creada; no se elimina ninguna base automáticamente. Compruebe la instancia '$ServerInstance', elimine manualmente la base creada si procede y repita con -RecoverOnly."
    }
    $ident = $Op.baseCreadaIdentidad
    Enter-MigrationLock # #83: otro puesto puede estar migrando esta base
    $tmpProbe = Get-CreatedDatabaseProbe -Name $tmpName
    $finalProbe = Get-CreatedDatabaseProbe -Name $db
    $target = $null; $targetProbe = $null
    if ($tmpProbe.Exists -and $tmpProbe.Marker.ToLowerInvariant() -eq $marker) { $target = $tmpName; $targetProbe = $tmpProbe }
    elseif ($finalProbe.Exists -and $finalProbe.Marker.ToLowerInvariant() -eq $marker) { $target = $db; $targetProbe = $finalProbe }
    if ($null -eq $target) {
        if ($tmpProbe.Exists) {
            throw "La base temporal [$tmpName] de esta operación existe pero no lleva su marcador (identidad distinta o creación a medias); no se elimina automáticamente. Compruébela, elimínela manualmente si procede y repita con -RecoverOnly."
        }
        if ($finalProbe.Exists -and $estado -in @("creada_temporal", "hecha")) {
            throw "La base [$db] de '$ServerInstance' no lleva el marcador de esta operación (identidad distinta: base sustituida o ajena) y la base creada por la operación ya no está; no se elimina. Compruebe la instancia y repita con -RecoverOnly."
        }
        Write-Host "  No queda ninguna base con el marcador de esta operación; la base [$db] existente (si la hay) no es suya y no se modifica." -ForegroundColor Yellow
        return
    }
    if ($null -ne $ident) {
        $sameIdent = ($targetProbe.FamilyGuid -eq ([string]$ident.familyGuid).ToLowerInvariant()) -and ($targetProbe.DatabaseGuid -eq ([string]$ident.databaseGuid).ToLowerInvariant())
        if ($sameIdent -and $estado -eq "hecha" -and $target -eq $db) { $sameIdent = ($targetProbe.CreateDate -eq [string]$ident.createDate) }
        if (-not $sameIdent) {
            throw "La base [$target] lleva el marcador de esta operación pero su identidad no coincide con la registrada (identidad distinta: family_guid/database_guid/create_date $($targetProbe.FamilyGuid)/$($targetProbe.DatabaseGuid)/$($targetProbe.CreateDate)); no se elimina. Compruébela y repita con -RecoverOnly."
        }
    }
    # La temporal tiene un nombre único de esta operación; la definitiva pudo actualizarla y usarla otro puesto (#83).
    if ($target -eq $db) { Assert-DatabaseCanBeDiscarded -State $State -StatePath $StatePath -FamilyGuid $targetProbe.FamilyGuid }
    $tq = $target.Replace("]", "]]")
    $tl = $target.Replace("'", "''")
    $dropSql = @"
SET NOCOUNT ON;
DECLARE @id INT = DB_ID(N'$tl');
IF @id IS NULL BEGIN PRINT N'DROP_CREATED_DB=ABSENT'; RETURN; END;
DECLARE @mk NVARCHAR(200) = NULL;
EXEC sp_executesql N'SELECT @mk = CAST(value AS NVARCHAR(200)) FROM [$tq].sys.extended_properties WHERE class = 0 AND name = N''GymInstalacionOperacion'';', N'@mk NVARCHAR(200) OUTPUT', @mk = @mk OUTPUT;
IF @mk IS NULL OR LOWER(@mk) <> N'$marker'
    THROW 51010, N'La base no lleva el marcador de esta operación (identidad distinta); no se elimina.', 1;
ALTER DATABASE [$tq] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
BEGIN TRY
    DROP DATABASE [$tq];
END TRY
BEGIN CATCH
    DECLARE @dropErr NVARCHAR(2048) = ERROR_MESSAGE();
    DECLARE @multiErr NVARCHAR(2048) = NULL;
    BEGIN TRY
        IF DB_ID(N'$tl') IS NOT NULL ALTER DATABASE [$tq] SET MULTI_USER;
    END TRY
    BEGIN CATCH
        SET @multiErr = ERROR_MESSAGE();
    END CATCH;
    DECLARE @dropMsg NVARCHAR(2048) = LEFT(N'DROP DATABASE falló: ' + @dropErr + ISNULL(N' | Además falló volver a MULTI_USER: ' + @multiErr, N''), 2047);
    THROW 51011, @dropMsg, 1;
END CATCH;
PRINT N'DROP_CREATED_DB=OK';
"@
    Write-Host "  Eliminando la base [$target] creada por esta instalación (marcador $marker e identidad verificados)..." -ForegroundColor Yellow
    $out = Invoke-GymLockedScript -Connection $script:MigrationLock -Query $dropSql -Description "Eliminación de la base creada por la instalación"
    if (-not (@($out) | Where-Object { $_ -match '^DROP_CREATED_DB=(OK|ABSENT)$' })) {
        throw "La eliminación de la base creada no confirmó DROP_CREATED_DB=OK."
    }
    if ((Get-CreatedDatabaseProbe -Name $target).Exists) { throw "La base [$target] sigue existiendo tras eliminarla." }
    Write-Host "  [OK] Base [$target] creada por la instalación eliminada; la instancia vuelve a su estado previo." -ForegroundColor Green
}

function New-MoveStep([string]$Id, [string]$From, [string]$To) {
    $s = [ordered]@{}
    $s["id"] = $Id
    $s["origen"] = $From
    $s["destino"] = $To
    $s["estado"] = "pendiente"
    return $s
}

function Get-MoveStepStatus($Step) {
    # 'hecho' o 'pendiente'. Para un paso iniciado (corte entre el renombrado y el registro) decide el sistema de archivos:
    # Directory.Move es atómico, así que exactamente uno de origen/destino existe.
    $estado = [string]$Step.estado
    if ($estado -eq "hecho") { return "hecho" }
    if ($estado -eq "pendiente" -or $estado -eq "deshecho") { return "pendiente" }
    $srcExists = Test-Path -LiteralPath ([string]$Step.origen)
    $dstExists = Test-Path -LiteralPath ([string]$Step.destino)
    if (-not $srcExists -and $dstExists) { return "hecho" }
    if ($srcExists -and -not $dstExists) { return "pendiente" }
    throw "Estado de carpetas inconsistente en el paso '$($Step.id)' ($estado): origen '$($Step.origen)' existe=$srcExists, destino '$($Step.destino)' existe=$dstExists."
}

function Test-AllMovesDone($Op) {
    foreach ($step in @($Op.pasos)) {
        if ($null -eq $step) { continue }
        if ((Get-MoveStepStatus $step) -ne "hecho") { return $false }
    }
    return $true
}

function Invoke-OperationMoves($State, [string]$StatePath) {
    $op = $State.operacionEnCurso
    foreach ($step in @($op.pasos)) {
        if ($null -eq $step) { continue }
        if ((Get-MoveStepStatus $step) -eq "hecho") {
            if ([string]$step.estado -ne "hecho") { $step["estado"] = "hecho"; Save-JsonFile -Path $StatePath -Object $State }
            continue
        }
        $step["estado"] = "iniciado"
        Save-JsonFile -Path $StatePath -Object $State
        Move-GymDirectoryAtomic ([string]$step.origen) ([string]$step.destino)
        Invoke-TestCrashPoint ("renombrado:" + [string]$step.id)
        $step["estado"] = "hecho"
        Save-JsonFile -Path $StatePath -Object $State
        Write-Host "  [OK] $(Split-Path -Leaf ([string]$step.origen)) -> $(Split-Path -Leaf ([string]$step.destino))" -ForegroundColor Green
    }
}

function Undo-OperationMoves($State, [string]$StatePath) {
    # Deshace en orden inverso los renombrados hechos. Cualquier fallo se propaga (nunca se ignora).
    $op = $State.operacionEnCurso
    $steps = @($op.pasos | Where-Object { $null -ne $_ })
    for ($i = $steps.Count - 1; $i -ge 0; $i--) {
        $step = $steps[$i]
        if ((Get-MoveStepStatus $step) -ne "hecho") {
            if ([string]$step.estado -ne "deshecho" -and [string]$step.estado -ne "pendiente") { $step["estado"] = "deshecho"; Save-JsonFile -Path $StatePath -Object $State }
            continue
        }
        $src = [string]$step.origen
        $dst = [string]$step.destino
        if (-not (Test-Path -LiteralPath $dst) -or (Test-Path -LiteralPath $src)) {
            throw "No se puede deshacer el paso '$($step.id)': se esperaba '$dst' presente y '$src' ausente."
        }
        $step["estado"] = "deshaciendo"
        Save-JsonFile -Path $StatePath -Object $State
        Move-GymDirectoryAtomic $dst $src
        $step["estado"] = "deshecho"
        Save-JsonFile -Path $StatePath -Object $State
        Write-Host "  [OK] Deshecho: $(Split-Path -Leaf $dst) -> $(Split-Path -Leaf $src)" -ForegroundColor Green
    }
}

function Get-AppRealVersion($Op, [string]$AppDir) {
    # Versión que hay realmente en 'app', comparando sus binarios con los manifiestos de destino y de origen.
    if (-not (Test-Path -LiteralPath $AppDir -PathType Container)) { return "ausente" }
    $dest = Read-ManifestFile ([string]$Op.manifiestoDestino)
    if ($null -ne $dest -and (Test-GymAppDirMatchesManifest -AppDir $AppDir -Manifest $dest)) { return "destino" }
    $orig = Read-ManifestFile ([string]$Op.manifiestoOrigen)
    if ($null -ne $orig -and (Test-GymAppDirMatchesManifest -AppDir $AppDir -Manifest $orig)) { return "origen" }
    return "desconocida"
}

function Test-CleanupPathAllowed([string]$Path, [string]$InstallRootPath) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    $root = [System.IO.Path]::GetFullPath($InstallRootPath).TrimEnd('\')
    $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    $parent = [System.IO.Path]::GetDirectoryName($full).TrimEnd('\')
    $leaf = [System.IO.Path]::GetFileName($full)
    if ($parent -ieq $root) {
        return ($leaf -ieq "app.nueva" -or $leaf -ieq "app.restaurando" -or $leaf -ieq "app.anterior" -or $leaf -like "app.anterior.prev-*" -or $leaf -like "app.revertida-*")
    }
    return ($full -ieq (Join-Path $root "estado\operacion"))
}

function Invoke-PendingCleanup($State, [string]$StatePath, [string]$InstallRootPath) {
    # Solo se ejecuta con la operación ya confirmada (operacionEnCurso vacía): nunca borra carpetas necesarias antes de confirmar.
    if ($null -ne $State.operacionEnCurso) { return }
    $pending = @($State.limpiezaPendiente | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($pending.Count -eq 0) { return }
    $remaining = New-Object System.Collections.Generic.List[string]
    foreach ($p in $pending) {
        if (-not (Test-CleanupPathAllowed -Path $p -InstallRootPath $InstallRootPath)) {
            Write-Warning "Se descarta de limpiezaPendiente una ruta no permitida: '$p'."
            continue
        }
        if (-not (Test-Path -LiteralPath $p)) { continue }
        try {
            Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction Stop
            Write-Host "  [OK] Limpieza tras confirmar: $p" -ForegroundColor DarkGray
        } catch {
            Write-Warning "No se pudo borrar '$p' (se reintentará en la próxima ejecución): $($_.Exception.Message)"
            $remaining.Add([string]$p)
        }
    }
    $State["limpiezaPendiente"] = @($remaining)
    Save-JsonFile -Path $StatePath -Object $State
}

function Complete-Operation($State, [string]$StatePath, [string]$InstallRootPath, [string]$AppDir, [string]$Via) {
    # Confirmación hacia delante: fija la versión activa y borra operacionEnCurso en UNA escritura; limpia después.
    $op = $State.operacionEnCurso
    $final = $op.estadoFinal
    $realVersion = Get-AppRealVersion -Op $op -AppDir $AppDir
    if ($realVersion -ne "destino") {
        throw "No se puede confirmar la operación: 'app' contiene la versión '$realVersion' y no la de destino ($($op.versionDestino)) según su manifiesto."
    }
    $mActual = Join-Path $script:StateDir "manifest-actual.json"
    $mAnterior = Join-Path $script:StateDir "manifest-anterior.json"
    if (-not [string]::IsNullOrWhiteSpace([string]$final.manifiestoAnterior)) {
        Copy-StateFile ([string]$final.manifiestoAnterior) $mAnterior
    } elseif (Test-Path -LiteralPath $mAnterior) {
        Remove-Item -LiteralPath $mAnterior -Force -ErrorAction Stop
    }
    Copy-StateFile ([string]$final.manifiestoActual) $mActual
    # DACL y propietario (Administradores) en todo InstallRoot: incluye lo creado en esta ejecución (app, staging, estado)
    [void](Set-GymInstallRootAcl -InstallRoot $InstallRootPath)

    $actual = ConvertTo-OrderedMap $final.actual
    $actual["huellaAplicacion"] = Get-AppFingerprint -AppDir $AppDir
    $State.actual = $actual
    $State.anterior = ConvertTo-OrderedMap $final.anterior
    if ([bool]$final.cambiarRespaldoPrevio) { $State.respaldoPrevioMigracion = ConvertTo-OrderedMap $final.respaldoPrevioMigracion }
    if ($null -ne $final.ultimoRespaldoSeguridadReversion) { $State["ultimoRespaldoSeguridadReversion"] = ConvertTo-OrderedMap $final.ultimoRespaldoSeguridadReversion }
    $State["limpiezaPendiente"] = @(@($State.limpiezaPendiente) + @($op.limpiezaTrasConfirmar) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ })
    $tipo = [string]$op.tipo
    $State.operacionEnCurso = $null
    Add-History $State $tipo ([string]$op.versionDestino) "OK" ([string]$final.detalleHistorial)
    if ($Via -eq "recuperacion") {
        Add-History $State "recuperacion" ([string]$op.versionDestino) "OK" "Operación interrumpida ($tipo, fase '$($op.fase)') completada hacia delante: base y 'app' ya estaban en la versión de destino."
    }
    Save-JsonFile -Path $StatePath -Object $State
    Write-Host "  [journal] Operación '$tipo' confirmada en la versión $($op.versionDestino)." -ForegroundColor DarkCyan
    Invoke-PendingCleanup -State $State -StatePath $StatePath -InstallRootPath $InstallRootPath
}

function Undo-Operation($State, [string]$StatePath, [string]$InstallRootPath, [string]$AppDir, [string]$HistoryAction, [string]$HistoryResult, [string]$HistoryDetail) {
    # Compensación hacia atrás: deshace renombrados, comprueba que 'app' es la versión de origen y restaura la base.
    # Si algo falla, conserva operacionEnCurso ('compensacion_incompleta' + detalle) y lanza error para -RecoverOnly.
    $op = $State.operacionEnCurso
    if (-not $op.Contains("faseAlCompensar") -or [string]::IsNullOrWhiteSpace([string]$op.faseAlCompensar)) { $op["faseAlCompensar"] = [string]$op.fase }
    Save-OperationPhase -State $State -StatePath $StatePath -Phase "compensando"
    try {
        Undo-OperationMoves -State $State -StatePath $StatePath
        if ([bool]$op.habiaApp) {
            if (-not (Test-Path -LiteralPath $AppDir -PathType Container)) {
                throw "Tras deshacer los renombrados no existe la carpeta 'app' de la versión de origen ($($op.versionOrigen))."
            }
            $real = Get-AppRealVersion -Op $op -AppDir $AppDir
            $origManifest = Read-ManifestFile ([string]$op.manifiestoOrigen)
            if ($null -ne $origManifest -and $real -ne "origen" -and -not (Test-GymAppDirMatchesManifest -AppDir $AppDir -Manifest $origManifest)) {
                throw "Tras deshacer los renombrados, 'app' no contiene la versión de origen ($($op.versionOrigen)) según su manifiesto (detectada: $real)."
            }
        }
        if ([bool]$op.afectaSql) {
            if (-not (Test-OperationTouchedSql $op)) {
                $aviso = Open-DatabaseAfterStop -State $State -StatePath $StatePath
                if (-not [string]::IsNullOrWhiteSpace($aviso)) { throw "La operación no se cierra mientras la base siga cerrada.$aviso" }
                Write-Host "  La operación no pasó de la fase '$(Get-OperationSqlPhase $op)': la base [$($script:DatabaseName)] no se modificó y NO se restaura (se conservan los cambios posteriores, p. ej. cobros de otros puestos)." -ForegroundColor Yellow
            } elseif ($SkipDatabase) {
                # Lo único que se toca es el acceso, si la propia operación lo cerró.
                $aviso = Open-DatabaseAfterStop -State $State -StatePath $StatePath
                if (-not [string]::IsNullOrWhiteSpace($aviso)) { throw "La operación no se cierra mientras la base siga cerrada.$aviso" }
                Write-Host "  La base [$($script:DatabaseName)] se conserva como está (-SkipDatabase): no se restaura ni se elimina." -ForegroundColor Yellow
            } elseif ($null -ne $op.respaldoRecuperacion) {
                Enter-MigrationLock
                Write-Host "  Compensando la base [$($script:DatabaseName)] con el respaldo registrado ($($op.respaldoRecuperacion.archivo))..." -ForegroundColor Yellow
                Restore-DatabaseFromBackup -State $State -StatePath $StatePath -Backup $op.respaldoRecuperacion -AllowNonOnlineTarget
            } elseif ([bool]$op.baseNueva) {
                Remove-OperationCreatedDatabase -State $State -StatePath $StatePath
            }
        }
    } catch {
        $detail = $_.Exception.Message.TrimEnd('.')
        if ($detail -notmatch 'SET MULTI_USER|siga cerrada|no se da por reabierta|No se cambi. el acceso') { $detail += (Open-DatabaseAfterStop -State $State -StatePath $StatePath) -replace '\.$', '' }
        $op["fase"] = "compensacion_incompleta"
        $op["detalleError"] = $detail
        $failEntry = [ordered]@{}
        $failEntry["fase"] = "compensacion_incompleta"
        $failEntry["fechaUtc"] = Get-UtcStamp
        $failEntry["detalle"] = $detail
        $op["historialFases"] = @($op["historialFases"]) + @($failEntry)
        Save-JsonFile -Path $StatePath -Object $State
        $next = if ($detail -match '-RecoverOnly -SkipDatabase') { "" }
            elseif ([bool]$op.baseConservada) { "; corrija la causa y ejecute Install-Gym.ps1 -RecoverOnly o, para conservar la base como está, -RecoverOnly -SkipDatabase" }
            else { "; corrija la causa y ejecute Install-Gym.ps1 -RecoverOnly" }
        throw "Compensación incompleta: $detail. La operación pendiente se conserva en estado\instalacion.json (fase 'compensacion_incompleta')$next."
    }
    $State["limpiezaPendiente"] = @(@($State.limpiezaPendiente) + @($op.limpiezaTrasDeshacer) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ })
    $State.operacionEnCurso = $null
    Add-History $State $HistoryAction ([string]$op.versionOrigen) $HistoryResult $HistoryDetail
    Save-JsonFile -Path $StatePath -Object $State
    Write-Host "  [journal] Operación '$($op.tipo)' compensada; estado coherente en la versión de origen ($($op.versionOrigen))." -ForegroundColor DarkCyan
    Invoke-PendingCleanup -State $State -StatePath $StatePath -InstallRootPath $InstallRootPath
}

function Invoke-PendingOperationRecovery($State, [string]$StatePath, [string]$InstallRootPath, [string]$AppDir) {
    $op = $State.operacionEnCurso
    if ($null -eq $op) { return $false }

    Write-Step "Recuperación de operación interrumpida"
    Write-Host "  Detectada operación pendiente: tipo=$($op.tipo), fase=$($op.fase), iniciada=$($op.iniciadaUtc), origen=$($op.versionOrigen), destino=$($op.versionDestino)" -ForegroundColor Yellow
    if ([int]$op.formatoOperacion -ne $script:OperationFormat) {
        throw "La operación pendiente tiene un formato de journal no soportado ($($op.formatoOperacion)); recupérela manualmente."
    }
    # Solo se admite para cerrar una operación cuya base ya se decidió no restaurar ni eliminar (#83).
    $keepDatabase = $RecoverOnly -and $SkipDatabase -and [bool]$op.baseConservada
    if ([bool]$op.afectaSql -and $SkipDatabase -and -not $keepDatabase -and ([bool]$op.accesoRestringido -or (Test-OperationTouchedSql $op))) {
        throw "La operación pendiente ($($op.tipo), fase '$($op.fase)') afecta a la base [$($script:DatabaseName)]; con -SkipDatabase no se puede recuperar sin desalinear aplicación y base. Se conserva en estado\instalacion.json: ejecute -RecoverOnly sin -SkipDatabase."
    }
    # Lo mismo que mira Open-DatabaseAfterStop: aunque se conserve la base, cerrar la operación puede tener que reabrirla (#111).
    $mayOpen = [bool]$op.accesoRestringido -or [bool]$op.restauracionIniciada
    if ([bool]$op.afectaSql -and ($mayOpen -or (-not $keepDatabase -and (Test-OperationTouchedSql $op)))) {
        # La compensación o confirmación solo es válida contra la MISMA instancia en la que se ejecutó la operación:
        # contra otra instancia, «la base no existe» o «identidad distinta» no dicen nada de la base real.
        $curInfo = Get-GymSqlInstanceInfo -ServerInstance $ServerInstance -Database $script:DatabaseName
        $opServerName = [string]$op.serverName
        if ([string]::IsNullOrWhiteSpace($opServerName)) {
            # Sin @@SERVERNAME registrado no se puede demostrar que es la misma instancia (el texto de -ServerInstance no basta).
            throw "La operación pendiente ($($op.tipo), fase '$($op.fase)') tocó la base pero el journal no registra el serverName (@@SERVERNAME) de la instancia en la que se ejecutó ('$($op.servidorSql)'); no se recupera automáticamente. Se conserva en estado\instalacion.json: compruebe en qué instancia se ejecutó, complete serverName en operacionEnCurso con su @@SERVERNAME o recupere manualmente, y repita con -RecoverOnly."
        }
        $sameInstance = $opServerName.Equals([string]$curInfo.ServerName, [System.StringComparison]::OrdinalIgnoreCase)
        $modo = if ($keepDatabase) { "-RecoverOnly -SkipDatabase" } else { "-RecoverOnly" }
        if (-not $sameInstance) {
            throw "La operación pendiente ($($op.tipo), fase '$($op.fase)') se ejecutó contra la instancia SQL '$($op.servidorSql)' ($opServerName) y ahora se indicó -ServerInstance '$ServerInstance' ($($curInfo.ServerName)). No se recupera contra otra instancia: se conserva en estado\instalacion.json. Repita $modo con -ServerInstance '$($op.servidorSql)'."
        }
        if ($mayOpen) {
            $mismatch = Get-OperationTargetMismatch -State $State -Info $curInfo
            if (-not [string]::IsNullOrWhiteSpace($mismatch)) {
                throw "La base [$($script:DatabaseName)] de '$ServerInstance' no se toca: $mismatch. La operación pendiente ($($op.tipo), fase '$($op.fase)') se conserva en estado\instalacion.json. Compruebe la base y repita $modo."
            }
        }
    }
    $phase = [string]$op.fase
    $dbAtDestination = (-not [bool]$op.afectaSql) -or ($phase -in @("base_migrada", "base_restaurada", "activando_app", "app_activada"))
    $compensating = $phase -in @("compensando", "compensacion_incompleta")
    $movesDone = Test-AllMovesDone $op
    $real = Get-AppRealVersion -Op $op -AppDir $AppDir
    Write-Host "  Fase registrada: $phase; base en destino: $dbAtDestination; renombrados completos: $movesDone; versión real de 'app' (manifiesto): $real."
    if (-not $compensating -and $dbAtDestination -and $movesDone -and $real -eq "destino") {
        Write-Host "  Decisión: completar hacia delante (la base y 'app' ya están en $($op.versionDestino))." -ForegroundColor Yellow
        if ([bool]$op.afectaSql) { Assert-OperationDatabaseReady -State $State -StatePath $StatePath }
        Complete-Operation -State $State -StatePath $StatePath -InstallRootPath $InstallRootPath -AppDir $AppDir -Via "recuperacion"
    } else {
        Write-Host "  Decisión: volver al estado de origen ($($op.versionOrigen))." -ForegroundColor Yellow
        $sqlDetail = if (-not [bool]$op.afectaSql) { "sin cambios en SQL" }
            elseif (-not (Test-OperationTouchedSql $op)) { "base sin tocar (fase '$(Get-OperationSqlPhase $op)'): no se restauró" }
            elseif ($keepDatabase) { "base conservada sin restaurar ni eliminar (-SkipDatabase)" }
            elseif ($null -ne $op.respaldoRecuperacion) { "base restaurada desde el respaldo registrado" }
            else { "base creada por la instalación eliminada" }
        Undo-Operation -State $State -StatePath $StatePath -InstallRootPath $InstallRootPath -AppDir $AppDir -HistoryAction "recuperacion" -HistoryResult "OK" `
            -HistoryDetail "Recuperada operación interrumpida ($($op.tipo), fase '$phase') hacia la versión de origen $($op.versionOrigen); carpetas devueltas; $sqlDetail."
    }
    Write-Host "  [OK] Recuperación completada." -ForegroundColor Green
    return $true
}

function New-Operation([string]$Tipo, [string]$FromVersion, [string]$ToVersion, [bool]$AffectsSql, [bool]$HadApp, $SqlInfo) {
    $op = [ordered]@{}
    $op["formatoOperacion"] = $script:OperationFormat
    $op["tipo"] = $Tipo
    $op["fase"] = "nueva"
    $op["iniciadaUtc"] = Get-UtcStamp
    $op["versionOrigen"] = $FromVersion
    $op["versionDestino"] = $ToVersion
    $op["afectaSql"] = $AffectsSql
    $op["baseNueva"] = $false
    # Presente desde #44: distingue un journal nuevo ('no_iniciada'/'iniciada'/'hecha'/'rechazada_existente') de uno de #38 (sin la clave).
    $op["creacionBase"] = "no_iniciada"
    $op["habiaApp"] = $HadApp
    $op["servidorSql"] = $ServerInstance
    $op["serverName"] = $(if ($null -ne $SqlInfo) { [string]$SqlInfo.ServerName } else { "" })
    $op["databaseName"] = $script:DatabaseName
    $op["familyGuid"] = $(if ($null -ne $SqlInfo) { [string]$SqlInfo.FamilyGuid } else { "" }) # vacío si la base la crea la operación
    $op["respaldoRecuperacion"] = $null
    # #83: marca que la operación deja en la base y última migración que aplica; con ellas se sabe si alguien la cambió después.
    $op["marcaBase"] = [Guid]::NewGuid().ToString("D")
    $op["nivelDestino"] = ""
    $op["restauracionIniciada"] = $false
    $op["accesoRestringido"] = $false
    $op["cerradaAlMigrar"] = $false
    $op["manifiestoOrigen"] = ""
    $op["manifiestoDestino"] = ""
    $op["pasos"] = @()
    $op["estadoFinal"] = $null
    $op["limpiezaTrasConfirmar"] = @()
    $op["limpiezaTrasDeshacer"] = @()
    $op["historialFases"] = @()
    return $op
}

function Initialize-OperationManifests($Op, [string]$OriginManifestPath, [string]$DestinationManifestPath) {
    $opDir = Join-Path $script:StateDir "operacion"
    if (Test-Path -LiteralPath $opDir) { Remove-Item -LiteralPath $opDir -Recurse -Force -ErrorAction Stop }
    New-Item -ItemType Directory -Path $opDir -Force | Out-Null
    if (-not [string]::IsNullOrWhiteSpace($OriginManifestPath) -and (Test-Path -LiteralPath $OriginManifestPath -PathType Leaf)) {
        $o = Join-Path $opDir "manifest-origen.json"
        Copy-StateFile $OriginManifestPath $o
        $Op["manifiestoOrigen"] = $o
    }
    if (-not (Test-Path -LiteralPath $DestinationManifestPath -PathType Leaf)) {
        throw "No existe el manifiesto de la versión de destino ('$DestinationManifestPath'); sin él no se puede comprobar qué versión hay realmente en 'app'. Operación cancelada sin cambios."
    }
    $d = Join-Path $opDir "manifest-destino.json"
    Copy-StateFile $DestinationManifestPath $d
    $Op["manifiestoDestino"] = $d
    return $opDir
}


# =====================================================================
function Invoke-GymInstallMain {
    # --- Parámetros desde plantilla de entorno (los explícitos tienen prioridad) ---
    $envConfig = @{}
    if (-not [string]::IsNullOrWhiteSpace($ConfigFile)) {
        $envConfig = Import-PowerShellDataFile -LiteralPath $ConfigFile
        foreach ($k in @($envConfig.Keys)) {
            if ($k -match '(?i)pass|pwd|secret|token') { throw "La plantilla de entorno no debe contener secretos (clave '$k')." }
            $v = $envConfig[$k]
            if ($v -is [string] -and $v.IndexOf('=') -ge 0) {
                $vCred = Get-GymConnectionStringCredentialKeys -ConnectionString $v
                if (-not $vCred.Parsed -or @($vCred.Kinds).Count -gt 0) {
                    throw "La plantilla de entorno contiene credenciales o una cadena no analizable en la clave '$k'."
                }
            }
        }
    }
    function Resolve-Setting([string]$Explicit, [string]$Key, [string]$Default) {
        if (-not [string]::IsNullOrWhiteSpace($Explicit)) { return $Explicit }
        if ($envConfig.ContainsKey($Key) -and -not [string]::IsNullOrWhiteSpace([string]$envConfig[$Key])) { return [string]$envConfig[$Key] }
        return $Default
    }
    $InstallRoot = Resolve-Setting $InstallRoot "InstallRoot" (Join-Path $env:ProgramFiles "SistemaGimnasio")
    $script:ServerInstance = Resolve-Setting $ServerInstance "ServerInstance" ".\SQLEXPRESS01"
    $ServerInstance = $script:ServerInstance
    $script:BackupDirectory = Resolve-Setting $BackupDirectory "BackupDirectory" ""
    $BackupDirectory = $script:BackupDirectory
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

    # ================= EXCLUSIÓN ENTRE PROCESOS (ANTES DE VERIFICAR, RECUPERAR O TOCAR NADA) =================
    # Mutex con nombre por InstallRoot (no crea nada en disco); el bloqueo exclusivo de archivo se toma al existir InstallRoot.
    Enter-InstallRootMutex -InstallRootPath $InstallRoot

    # ================= VERIFICACIÓN DEL PAQUETE (ANTES DE CUALQUIER CAMBIO EN EL PUESTO) =================
    # .sha256 publicado + manifiesto leídos dentro del .zip sin extraer: sin carpetas nuevas, sin ACL, sin recuperación ni RESTORE.
    $isInstallMode = -not ($Rollback -or $RecoverOnly -or $DiagnoseOnly)
    $pkg = $null
    if ($isInstallMode) {
        if ([string]::IsNullOrWhiteSpace($PackagePath)) {
            $candidate = Split-Path -Parent $PSScriptRoot
            if (Test-Path -LiteralPath (Join-Path $candidate "manifest.json")) { $PackagePath = $candidate } else { throw "Indique -PackagePath (paquete .zip o directorio extraído)." }
        }
        Write-Step "Verificación del paquete (antes de modificar el puesto)"
        $resolvedPackagePath = (Resolve-Path -LiteralPath $PackagePath).Path
        $pkg = [ordered]@{ Path = $resolvedPackagePath; IsZip = $false; Sha256 = ""; Manifest = $null; ManifestSha256 = "" }
        if (Test-Path -LiteralPath $resolvedPackagePath -PathType Leaf) {
            # El .zip se abre UNA sola vez (FileShare.Read: nadie puede escribirlo, renombrarlo ni borrarlo) y el mismo
            # stream sirve para el SHA-256 publicado, el manifiesto y la extracción posterior (sin ventana TOCTOU).
            $script:PackageStream = Open-GymZipStream -ZipPath $resolvedPackagePath
            $zipCheck = Test-GymZipPackage -ZipPath $resolvedPackagePath -Stream $script:PackageStream
            Write-Host "  [OK] Archivo .sha256 del paquete verificado: $($zipCheck.Sha256)" -ForegroundColor Green
            if (@($zipCheck.Problems).Count -gt 0) {
                throw ("Paquete alterado o incompleto; instalación cancelada sin cambios:`n  - " + (@($zipCheck.Problems) -join "`n  - "))
            }
            $pkg.IsZip = $true
            $pkg.Sha256 = $zipCheck.Sha256
            $pkg.Manifest = $zipCheck.Manifest
            $pkg.ManifestSha256 = $zipCheck.ManifestSha256
        } else {
            $pkg.Manifest = Read-GymManifest -PackageRoot $resolvedPackagePath
            $dirProblems = Test-GymPackageIntegrity -PackageRoot $resolvedPackagePath -Manifest $pkg.Manifest
            if ($dirProblems.Count -gt 0) {
                throw ("Paquete alterado o incompleto; instalación cancelada sin cambios:`n  - " + ($dirProblems -join "`n  - "))
            }
            $pkg.ManifestSha256 = Get-GymFileSha256 -Path (Join-Path $resolvedPackagePath "manifest.json")
        }
        Write-Host "  [OK] Integridad SHA-256 verificada (-Force): $(@($pkg.Manifest.archivos).Count) archivos; versión $($pkg.Manifest.version) ($($pkg.Manifest.arquitectura.ensambladoPrincipal))." -ForegroundColor Green
        Invoke-TestHoldPoint "paquete_verificado"
    }

    if (-not (Test-Path -LiteralPath $InstallRoot)) {
        if (-not $isInstallMode) { throw "No existe la carpeta de instalación '$InstallRoot'." }
        New-Item -ItemType Directory -Path $InstallRoot -Force | Out-Null
    }
    $InstallRoot = (Resolve-Path -LiteralPath $InstallRoot).Path
    if (-not $DiagnoseOnly) { Enter-InstallRootFileLock -ResolvedRoot $InstallRoot }
    $appDir = Join-Path $InstallRoot "app"
    $previousDir = Join-Path $InstallRoot "app.anterior"
    $script:StateDir = Join-Path $InstallRoot "estado"
    $statePath = Join-Path $script:StateDir "instalacion.json"
    $logsDir = Join-Path $InstallRoot "logs"
    $script:WorkDir = Join-Path $InstallRoot "staging"
    if (-not $DiagnoseOnly) {
        foreach ($d in @($script:StateDir, $logsDir, $script:WorkDir)) { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null } }
        # ACL NTFS restringida (propietario Administradores en todo el árbol). Falla cerrada si no se puede asegurar.
        $aclCheck = Test-GymInstallRootAcl -InstallRoot $InstallRoot
        if (-not $aclCheck.Compliant) {
            [void](Set-GymInstallRootAcl -InstallRoot $InstallRoot)
            Write-Host "  [ACL OK] ACL restringida aplicada y verificada en $InstallRoot (propietario Administradores; SYSTEM/Administradores escriben; usuarios solo lectura/ejecución)." -ForegroundColor Green
        }
    }

    $stamp = (Get-Date).ToUniversalTime().ToString("yyyyMMdd_HHmmss")
    if (Test-Path -LiteralPath $logsDir -PathType Container) {
        $logFile = Join-Path $logsDir "install-$stamp-$PID.log"
        [System.IO.File]::Open($logFile, [System.IO.FileMode]::CreateNew).Dispose()
        Set-GymOwnerAdministrators -Path $logFile
        try {
            Start-Transcript -LiteralPath $logFile -Append | Out-Null
            $script:TranscriptStarted = $true
            $script:TranscriptPath = $logFile
        } catch {
            Write-Warning "No se pudo iniciar la transcripción en '$logFile': $($_.Exception.Message)"
        }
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
        $manifest = Read-ManifestFile (Join-Path $script:StateDir "manifest-actual.json")
        $diag = Write-PuestoRecord -AppDir $appDir -Manifest $manifest -Action "diagnostico" -State $state -InstallRootPath $InstallRoot
        if ($diag.errores -gt 0) { $script:ExitCode = 2 }
        return
    }

    # ================= RECUPERACIÓN DE OPERACIÓN INTERRUMPIDA Y LIMPIEZA PENDIENTE =================
    $recovered = $false
    if ($null -ne $state.operacionEnCurso) {
        $recovered = Invoke-PendingOperationRecovery -State $state -StatePath $statePath -InstallRootPath $InstallRoot -AppDir $appDir
        $state = Get-InstallState -StatePath $statePath
    }
    Invoke-PendingCleanup -State $state -StatePath $statePath -InstallRootPath $InstallRoot
    if ($RecoverOnly) {
        if (-not $recovered) { Write-Host "  No hay operaciones interrumpidas pendientes de recuperación." -ForegroundColor Green }
        if ($recovered -and (Test-Path -LiteralPath $appDir -PathType Container)) {
            $manifest = Read-ManifestFile (Join-Path $script:StateDir "manifest-actual.json")
            $diag = Write-PuestoRecord -AppDir $appDir -Manifest $manifest -Action "recuperacion" -State $state -InstallRootPath $InstallRoot
            if ($diag.errores -gt 0) { $script:ExitCode = 2 }
        }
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
            Enter-MigrationLock
            $sqlInfo = Get-GymSqlInstanceInfo -ServerInstance $ServerInstance -Database $script:DatabaseName
            if (-not $sqlInfo.DatabaseExists) {
                throw "La base [$($script:DatabaseName)] no existe en '$ServerInstance'; reversión cancelada."
            }
            # La conexión conservada (la de la app activa) debe apuntar a la instancia y base que se van a restaurar
            Assert-AppConnectionMatchesTarget -AppDir $appDir -SqlInfo $sqlInfo -Operation "reversión"
            [void](Assert-BackupDirectoryReady -SqlInfo $sqlInfo -Reason "revertir de $fromVersion a $toVersion" -CheckSharedAccess)
            # Existencia, SHA-256 completo, identidad RESTORE HEADERONLY, VERIFYONLY WITH CHECKSUM ANTES del respaldo de seguridad
            Assert-GymBackupMatchesTarget -Backup $backup -SqlInfo $sqlInfo -ServerInstance $ServerInstance -DatabaseName $script:DatabaseName
            Write-Host "  [OK] Respaldo previo verificado (existencia, SHA-256 completo, RESTORE HEADERONLY/VERIFYONLY e identidad de instancia/base)." -ForegroundColor Green
            # #83: revertir descarta todo lo posterior a la actualización; nunca sin decirlo y sin una confirmación explícita, que vale
            # solo para lo que se mostró (código del contenido de la base, la reversión, el respaldo y el puesto).
            $shownPhoto = ""
            $scope = Get-RollbackScope -FromVersion $fromVersion -ToVersion $toVersion -Backup $backup -InstallRootPath $InstallRoot
            try {
                $changes = Get-GymDatabaseChanges -Connection $script:MigrationLock -Database $script:DatabaseName -Marker ([string]$backup.marca) -Level ([string]$backup.nivelDestino) -Property "GymActualizacionInstalador" -Photo ([ref]$shownPhoto)
                $shownCode = Get-GymDatabaseSnapshotCode -Photo $shownPhoto -Scope $scope
            } catch {
                throw "No se puede comprobar qué se perdería al revertir a ${toVersion}: $($_.Exception.Message). Reversión cancelada sin cambios. Corrija la causa y repita; si no es posible, respalde la base y siga con $fromVersion o instale una versión corregida."
            }
            if ($changes.Count -gt 0) {
                $lost = $changes -join "; "
                if (-not $shownCode.Equals($ConfirmarPerdidaDatos.Trim(), [System.StringComparison]::OrdinalIgnoreCase)) {
                    $stale = if ([string]::IsNullOrWhiteSpace($ConfirmarPerdidaDatos)) { "" } else { "El código indicado no corresponde a lo que hay ahora en la base, a este respaldo o a este puesto. " }
                    throw "${stale}La base [$($script:DatabaseName)] cambió, o pudo cambiar, desde la actualización a $fromVersion, y revertir a $toVersion descartaría esos cambios: $lost. Se restauraría '$($backup.archivo)' (respaldo del $($backup.fechaUtc)). Reversión cancelada sin cambios. Para conservarlos, siga con $fromVersion o instale una versión corregida. Para revertir y perder exactamente eso, cierre la aplicación en todos los puestos y repita en este puesto con -ConfirmarPerdidaDatos ${shownCode}: solo quedará en el respaldo de seguridad que se toma antes de restaurar."
                }
                Write-Warning "Se descartan cambios posteriores a la actualización (-ConfirmarPerdidaDatos): $lost. Quedan solo en el respaldo de seguridad."
            }
            Invoke-TestHoldPoint "reversion_comprobada"
        }

        # 2. Preparar app.restaurando con connectionStrings vigentes ANTES de tocar la base
        $stagingRestoreDir = Join-Path $InstallRoot "app.restaurando"
        if (Test-Path -LiteralPath $stagingRestoreDir) { Remove-Item -LiteralPath $stagingRestoreDir -Recurse -Force -ErrorAction Stop }
        Copy-Item -LiteralPath $previousDir -Destination $stagingRestoreDir -Recurse
        [void](Preserve-ConnectionStringsFromActiveApp -SourceAppDir $appDir -TargetAppDir $stagingRestoreDir)
        $revertedDir = Join-Path $InstallRoot ("app.revertida-" + ($fromVersion -replace '[^0-9A-Za-z.\-]', '_') + "-" + $stamp)

        # 3. Journal: preparado (respaldo de seguridad persistido ANTES de RESTORE)
        $opPersisted = $false
        $opDir = ""
        try {
            $op = New-Operation -Tipo "reversion" -FromVersion $fromVersion -ToVersion $toVersion -AffectsSql (-not $SkipDatabase) -HadApp $true -SqlInfo $sqlInfo
            $opDir = Initialize-OperationManifests -Op $op -OriginManifestPath (Join-Path $script:StateDir "manifest-actual.json") -DestinationManifestPath (Join-Path $script:StateDir "manifest-anterior.json")
            $op["pasos"] = @(
                (New-MoveStep "app_a_revertida" $appDir $revertedDir),
                (New-MoveStep "restaurando_a_app" $stagingRestoreDir $appDir)
            )
            $final = [ordered]@{}
            $newActual = ConvertTo-OrderedMap $state.anterior
            $newActual["reactivadaUtc"] = Get-UtcStamp
            $final["actual"] = $newActual
            $final["anterior"] = $null
            $final["cambiarRespaldoPrevio"] = (-not $SkipDatabase)
            $final["respaldoPrevioMigracion"] = $null
            $final["ultimoRespaldoSeguridadReversion"] = $null
            $final["manifiestoActual"] = [string]$op.manifiestoDestino
            $final["manifiestoAnterior"] = ""
            $final["detalleHistorial"] = "Desde $fromVersion; base restaurada: $(-not $SkipDatabase)"
            $op["estadoFinal"] = $final
            $op["limpiezaTrasConfirmar"] = @($revertedDir, $previousDir, $opDir)
            $op["limpiezaTrasDeshacer"] = @($stagingRestoreDir, $opDir)
            if (-not $SkipDatabase) {
                # Con la base cerrada a la aplicación (y anotado antes en el journal), lo que hay debe ser lo que se mostró: si no, se
                # descartaría algo que nadie autorizó. Solo entonces se marca; desde la marca, cualquier cambio detiene el RESTORE.
                $state.operacionEnCurso = $op
                $opPersisted = $true
                Save-JsonFile -Path $statePath -Object $state
                Set-DatabaseAccess -State $state -StatePath $statePath -Access "RESTRICTED_USER"
                $closedPhoto = ""
                [void](Get-GymDatabaseChanges -Connection $script:MigrationLock -Database $script:DatabaseName -Photo ([ref]$closedPhoto))
                if ((Get-GymDatabaseSnapshotCode -Photo $closedPhoto -Scope $scope) -ne $shownCode) {
                    $late = @(Compare-GymDatabaseSnapshot -Before (ConvertFrom-GymDatabaseSnapshot $shownPhoto) -Now (ConvertFrom-GymDatabaseSnapshot $closedPhoto)) -join "; "
                    throw "La base cambió después de comprobar qué se perdería: $late. Reversión cancelada sin cambios. Cierre la aplicación en todos los puestos y repita"
                }
                Set-OperationMark -Op $op
                Set-DatabaseAccess -State $state -StatePath $statePath -Access "MULTI_USER"
                $safety = Invoke-PreMigrationBackup -Reason "revertir de $fromVersion a $toVersion (respaldo de seguridad del estado actual)" -SqlInfo $sqlInfo
                $op["respaldoRecuperacion"] = $safety
                $op["respaldoObjetivo"] = $backup
                $final["ultimoRespaldoSeguridadReversion"] = $safety
                $state["ultimoRespaldoSeguridadReversion"] = $safety
                Assert-MigrationLockHeld
            }
            $state.operacionEnCurso = $op
            $opPersisted = $true
            Save-OperationPhase -State $state -StatePath $statePath -Phase "preparado"
        } catch {
            if ($opPersisted -and [string]$op.fase -eq "nueva") {
                # Nada restaurado aún: reabre la base, retira lo preparado y cierra el journal.
                $prepErr = $_.Exception.Message
                Undo-Operation -State $state -StatePath $statePath -InstallRootPath $InstallRoot -AppDir $appDir -HistoryAction "reversion" -HistoryResult "FALLO" -HistoryDetail "Cancelada antes de restaurar. Detalle: $prepErr"
            }
            if (-not $opPersisted) {
                Remove-Item -LiteralPath $stagingRestoreDir -Recurse -Force -ErrorAction SilentlyContinue
                if (-not [string]::IsNullOrWhiteSpace($opDir)) { Remove-Item -LiteralPath $opDir -Recurse -Force -ErrorAction SilentlyContinue }
            }
            throw
        }

        # 4. Restaurar la base
        if (-not $SkipDatabase) {
            try {
                Save-OperationPhase -State $state -StatePath $statePath -Phase "restaurando_base"
                Restore-DatabaseFromBackup -State $state -StatePath $statePath -Backup $backup
                Save-OperationPhase -State $state -StatePath $statePath -Phase "base_restaurada"
            } catch {
                $restoreErr = $_.Exception.Message
                Write-Host "  [ERROR] Falló la restauración de base durante -Rollback: $restoreErr" -ForegroundColor Red
                Undo-Operation -State $state -StatePath $statePath -InstallRootPath $InstallRoot -AppDir $appDir -HistoryAction "reversion" -HistoryResult "FALLO" -HistoryDetail "Fallo al restaurar base; compensada desde respaldo de seguridad. Detalle: $restoreErr"
                throw "Reversión cancelada por error al restaurar la base; el estado previo ($fromVersion) fue compensado. Detalle: $restoreErr"
            }
        }

        # 5. Activación de carpetas (cada renombrado registrado) con compensación
        try {
            Save-OperationPhase -State $state -StatePath $statePath -Phase "activando_app"
            Invoke-OperationMoves -State $state -StatePath $statePath
            Save-OperationPhase -State $state -StatePath $statePath -Phase "app_activada"
        } catch {
            $actErr = $_.Exception.Message
            Write-Host "  [ERROR] Falló la activación de carpetas durante -Rollback: $actErr" -ForegroundColor Red
            Write-Host "  Compensando carpetas y base de datos para mantener la versión $fromVersion coherente..." -ForegroundColor Yellow
            Undo-Operation -State $state -StatePath $statePath -InstallRootPath $InstallRoot -AppDir $appDir -HistoryAction "reversion" -HistoryResult "FALLO" -HistoryDetail "Fallo al activar carpetas; app y base compensadas a $fromVersion. Detalle: $actErr"
            throw "Reversión fallida al activar archivos; se compensaron carpetas y base de datos al estado previo ($fromVersion). Detalle: $actErr"
        }

        # 6. Confirmar (y solo después borrar app.revertida y app.anterior)
        Complete-Operation -State $state -StatePath $statePath -InstallRootPath $InstallRoot -AppDir $appDir -Via "normal"
        $manifest = Read-ManifestFile (Join-Path $script:StateDir "manifest-actual.json")
        $diag = Write-PuestoRecord -AppDir $appDir -Manifest $manifest -Action "reversion" -State $state -InstallRootPath $InstallRoot
        Write-Host "`n[OK] Reversión completada: versión activa $toVersion." -ForegroundColor Green
        if ($diag.errores -gt 0) { $script:ExitCode = 2 }
        return
    }

    # ================= INSTALACIÓN / ACTUALIZACIÓN =================
    $manifest = $pkg.Manifest
    $packageHash = $pkg.Sha256
    $packageRoot = $pkg.Path
    $extracted = $false
    if ($pkg.IsZip) {
        $packageRoot = Expand-GymPackage -PackagePath $pkg.Path -StagingRoot $script:WorkDir -Stream $script:PackageStream
        $extracted = $true
    }
    try {
        # El contenido extraído debe ser exactamente el verificado al inicio (mismo manifest.json y mismos archivos)
        $extractedManifestSha = Get-GymFileSha256 -Path (Join-Path $packageRoot "manifest.json")
        if ($extractedManifestSha -ne $pkg.ManifestSha256) {
            throw "El manifest.json extraído no coincide con el verificado al inicio; instalación cancelada sin cambios."
        }
        $problems = Test-GymPackageIntegrity -PackageRoot $packageRoot -Manifest $manifest
        if ($problems.Count -gt 0) {
            throw ("Paquete alterado tras la verificación inicial; instalación cancelada sin cambios:`n  - " + ($problems -join "`n  - "))
        }
        $newVersion = [string]$manifest.version

        $isUpdate = ($null -ne $state.actual) -and (Test-Path -LiteralPath $appDir -PathType Container)
        if ($isUpdate -and [string]$state.actual.version -eq $newVersion -and -not $Force) {
            Write-Host "  La versión $newVersion ya está activa. Use -Force para reinstalar. Sin cambios." -ForegroundColor Yellow
            return
        }
        $action = if ($isUpdate) { "actualizacion" } else { "instalacion" }
        $fromVersion = if ($isUpdate) { [string]$state.actual.version } else { "" }
        Write-Host "  Operación: $action $(if ($isUpdate) { "desde $fromVersion " })a $newVersion"

        # --- Prerrequisitos ---
        Write-Step "Prerrequisitos"
        $netRelease = Get-GymNetFrameworkRelease
        if ($netRelease -lt 528040) { throw ".NET Framework 4.8 no está instalado (Release $netRelease). Instálelo antes de continuar." }
        Write-Host "  [OK] .NET Framework 4.8 (Release $netRelease)" -ForegroundColor Green
        if ($isUpdate) { Assert-NoRunningGymProcesses -AppDir $appDir }

        # --- Preparar app.nueva y validar SDK/config/SQL ANTES de tocar la base ---
        Write-Step "Preparación de la aplicación"
        $newAppDir = Join-Path $InstallRoot "app.nueva"
        if (Test-Path -LiteralPath $newAppDir) { Remove-Item -LiteralPath $newAppDir -Recurse -Force -ErrorAction Stop }
        Copy-Item -LiteralPath (Join-Path $packageRoot "app") -Destination $newAppDir -Recurse
        $sqlInfo = $null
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
            # en instalación nueva, escribir autenticación integrada contra ServerInstance (coherente por construcción).
            $preservedSec = $null
            $cfgsMigradosTls = @()
            if ($isUpdate) {
                $preservedSec = Preserve-ConnectionStringsFromActiveApp -SourceAppDir $appDir -TargetAppDir $newAppDir
            }
            # Política TLS de la app (#39): misma regla que Gym_System.Core.ValidadorConexionSql del paquete.
            $coreDllNueva = Join-Path $newAppDir "Gym_System.Core.dll"
            if (-not (Test-Path -LiteralPath $coreDllNueva)) { throw "El paquete no contiene Gym_System.Core.dll; instalación cancelada sin cambios." }
            if ($null -eq $preservedSec -or (-not $preservedSec.IsEncrypted -and $preservedSec.ConnectionStrings.Count -eq 0)) {
                $defaultCs = "Data Source=$ServerInstance;Initial Catalog=$($script:DatabaseName);Integrated Security=True"
                if ($null -ne (Test-GymConnectionStringTls -ConnectionString $defaultCs -CoreAssemblyPath $coreDllNueva)) {
                    $defaultCs = Add-GymConnectionStringTls -ConnectionString $defaultCs
                    Write-Host "  Cadena GymDbConnection: autenticación integrada contra $ServerInstance (instancia de red: Encrypt=True;TrustServerCertificate=False)."
                } else {
                    Write-Host "  Cadena GymDbConnection: autenticación integrada contra $ServerInstance."
                }
                $defaultConns = @{ GymDbConnection = @{ connectionString = $defaultCs; providerName = "System.Data.SqlClient" } }
                foreach ($cfg in @("Sistema_Gimnasio.exe.config", "BiometricApp.exe.config")) {
                    $p = Join-Path $newAppDir $cfg
                    if (Test-Path -LiteralPath $p) { Set-GymConnectionStrings -ConfigPath $p -ConnectionStrings $defaultConns }
                }
            } else {
                foreach ($cfg in @("Sistema_Gimnasio.exe.config", "BiometricApp.exe.config")) {
                    $p = Join-Path $newAppDir $cfg
                    if (-not (Test-Path -LiteralPath $p)) { continue }
                    $effTls = Get-GymEffectiveConnectionString -ConfigPath $p
                    if (-not $effTls.Exists -or [string]::IsNullOrWhiteSpace($effTls.ConnectionString)) { continue }
                    $rechazoTls = Test-GymConnectionStringTls -ConnectionString $effTls.ConnectionString -CoreAssemblyPath $coreDllNueva
                    if ($null -eq $rechazoTls) { continue }
                    if ($effTls.IsEncrypted) {
                        throw "La cadena GymDbConnection conservada (cifrada) en '$cfg' sería rechazada por la nueva versión: $rechazoTls Descífrela, añada Encrypt=True;TrustServerCertificate=False y vuelva a cifrarla. Actualización cancelada sin cambios."
                    }
                    if (-not $MigrarCadenaConexionTls) {
                        throw "La cadena GymDbConnection conservada en '$cfg' sería rechazada por la nueva versión: $rechazoTls Corríjala (certificado TLS válido en el servidor) o vuelva a ejecutar con -MigrarCadenaConexionTls. Actualización cancelada sin cambios."
                    }
                    $csTls = Add-GymConnectionStringTls -ConnectionString $effTls.ConnectionString
                    Set-GymConnectionStrings -ConfigPath $p -ConnectionStrings @{ GymDbConnection = @{ connectionString = $csTls; providerName = "System.Data.SqlClient" } }
                    $cfgsMigradosTls += $cfg
                    Write-Host "  Cadena GymDbConnection de '$cfg' migrada a Encrypt=True;TrustServerCertificate=False en la nueva versión (-MigrarCadenaConexionTls); se verificará antes de activarla."
                }
            }
            if ($cfgsMigradosTls.Count -gt 0 -and $SkipDatabase) {
                Assert-MigratedTlsConnection -NewAppDir $newAppDir -ConfigNames $cfgsMigradosTls -SqlInfo $null
            }

            # Validación temprana de SQL / modo red / coherencia app-instancia ANTES de modificar nada en SQL
            if (-not $SkipDatabase) {
                $isRemotePre = Test-GymIsRemoteSqlInstance -ServerInstance $ServerInstance
                if ($isRemotePre -and -not [string]::IsNullOrWhiteSpace($BackupDirectory) -and -not (Test-GymUncPath -Path $BackupDirectory)) {
                    throw "En modo red (instancia remota '$ServerInstance'), -BackupDirectory debe ser una ruta UNC compartida (\\servidor\recurso\...) accesible por el servicio SQL Server y por este puesto. Ruta local rechazada: '$BackupDirectory'."
                }
                # Desde aquí ningún otro puesto con este instalador puede migrar ni restaurar la base: lo que se comprueba sigue siendo cierto al migrar.
                Enter-MigrationLock
                $sqlInfo = Get-GymSqlInstanceInfo -ServerInstance $ServerInstance -Database $script:DatabaseName
                if ($isUpdate) {
                    # Siempre (también con -InitializeDatabase y base inexistente en el destino): la app conservada y la
                    # instancia que se va a migrar/inicializar deben ser la misma.
                    # Si la base aún no existe (-InitializeDatabase), la instancia se compara conectando a 'master'.
                    # #47: la cadena candidata migrada a TLS (la que usará la versión nueva) se prueba primero; después, la conservada.
                    if ($cfgsMigradosTls.Count -gt 0) {
                        Assert-MigratedTlsConnection -NewAppDir $newAppDir -ConfigNames $cfgsMigradosTls -SqlInfo $sqlInfo -AllowMissingDatabase:(-not $sqlInfo.DatabaseExists)
                    }
                    Assert-AppConnectionMatchesTarget -AppDir $appDir -SqlInfo $sqlInfo -Operation "actualización" -AllowMissingDatabase:(-not $sqlInfo.DatabaseExists)
                }
                if (-not $sqlInfo.DatabaseExists -and -not $InitializeDatabase) {
                    throw "La base [$($script:DatabaseName)] no existe en $ServerInstance. Use -InitializeDatabase para crearla desde database\SistemaGimnasio.sql (verifique la instancia)."
                }
                if ($sqlInfo.DatabaseExists) {
                    if (-not $sqlInfo.DatabaseStatus.Equals("ONLINE", [System.StringComparison]::OrdinalIgnoreCase)) {
                        throw "La base [$($script:DatabaseName)] en '$($sqlInfo.ServerName)' está en estado '$($sqlInfo.DatabaseStatus)' (se requiere ONLINE). Si hubo una operación interrumpida, ejecute con -RecoverOnly."
                    }
                    Assert-PackageMigrationsNotOlder -PackageRoot $packageRoot
                    [void](Assert-BackupDirectoryReady -SqlInfo $sqlInfo -Reason "migrar a $newVersion" -CheckSharedAccess)
                }
            }
        } catch {
            Remove-Item -LiteralPath $newAppDir -Recurse -Force -ErrorAction SilentlyContinue
            throw
        }

        # --- Journal: preparado (si algo falla antes de persistirlo, se retira app.nueva: aún no hay nada que compensar) ---
        $opPersisted = $false
        $opDir = ""
        try {
            $hadOrphanApp = (-not $isUpdate) -and (Test-Path -LiteralPath $appDir)
            $op = New-Operation -Tipo $action -FromVersion $fromVersion -ToVersion $newVersion -AffectsSql (-not $SkipDatabase) -HadApp ($isUpdate -or $hadOrphanApp) -SqlInfo $sqlInfo
            $packageManifestPath = Join-Path $packageRoot "manifest.json"
            $originManifestPath = if ($isUpdate) { Join-Path $script:StateDir "manifest-actual.json" } else { "" }
            $opDir = Initialize-OperationManifests -Op $op -OriginManifestPath $originManifestPath -DestinationManifestPath $packageManifestPath
            $prevBackupFolder = Join-Path $InstallRoot ("app.anterior.prev-" + $stamp)
            $steps = @()
            if ($isUpdate -or $hadOrphanApp) {
                if (Test-Path -LiteralPath $previousDir) { $steps += ,(New-MoveStep "anterior_a_prev" $previousDir $prevBackupFolder) }
                $steps += ,(New-MoveStep "app_a_anterior" $appDir $previousDir)
            }
            $steps += ,(New-MoveStep "nueva_a_app" $newAppDir $appDir)
            $op["pasos"] = $steps

            $actualInfo = [ordered]@{}
            $actualInfo["version"] = $newVersion
            $actualInfo["commit"] = [string]$manifest.commit
            $actualInfo["arquitectura"] = [string]$manifest.arquitectura.ensambladoPrincipal
            $actualInfo["instaladaUtc"] = Get-UtcStamp
            $actualInfo["paquete"] = [System.IO.Path]::GetFileName($pkg.Path)
            $actualInfo["paqueteSha256"] = $packageHash
            $actualInfo["migracionesAplicadas"] = @()
            $actualInfo["baseCreada"] = $false
            $actualInfo["servidorSql"] = $ServerInstance
            $actualInfo["serverNameSql"] = $(if ($null -ne $sqlInfo) { [string]$sqlInfo.ServerName } else { "" })
            $final = [ordered]@{}
            $final["actual"] = $actualInfo
            if ($isUpdate) {
                $final["anterior"] = ConvertTo-OrderedMap $state.actual
            } elseif ($hadOrphanApp) {
                $orphan = [ordered]@{}
                $orphan["version"] = "desconocida"
                $orphan["nota"] = "Carpeta app existente sin registro previo"
                $final["anterior"] = $orphan
            } else {
                $final["anterior"] = $null
            }
            $final["cambiarRespaldoPrevio"] = $false
            $final["respaldoPrevioMigracion"] = $null
            $final["ultimoRespaldoSeguridadReversion"] = $null
            $final["manifiestoActual"] = [string]$op.manifiestoDestino
            $final["manifiestoAnterior"] = [string]$op.manifiestoOrigen
            $final["detalleHistorial"] = ""
            $op["estadoFinal"] = $final
            $op["limpiezaTrasConfirmar"] = @($prevBackupFolder, $opDir)
            $op["limpiezaTrasDeshacer"] = @($newAppDir, $opDir)

            if (-not $SkipDatabase) {
                $op["nivelDestino"] = [string](Get-GymPackageMigrationNumber -MigrationsDirectory (Join-Path $packageRoot "database\migrations"))
                if ($sqlInfo.DatabaseExists) {
                    Set-OperationMark -Op $op
                    $preBackup = Invoke-PreMigrationBackup -Reason "migrar a $newVersion" -SqlInfo $sqlInfo
                    $preBackup["paraVersion"] = $newVersion
                    $preBackup["desdeVersion"] = $fromVersion
                    $preBackup["marca"] = [string]$op.marcaBase
                    $preBackup["nivelDestino"] = [string]$op.nivelDestino
                    $op["respaldoRecuperacion"] = $preBackup
                    $final["cambiarRespaldoPrevio"] = $true
                    $final["respaldoPrevioMigracion"] = $preBackup
                } else {
                    $op["baseNueva"] = $true
                }
                # Última comprobación antes de migrar, todavía sin nada que compensar: el bloqueo sigue siendo nuestro y la base no avanzó.
                Assert-MigrationLockHeld
                if ($sqlInfo.DatabaseExists) { Assert-PackageMigrationsNotOlder -PackageRoot $packageRoot }
            }
            $state.operacionEnCurso = $op
            $opPersisted = $true
            Save-OperationPhase -State $state -StatePath $statePath -Phase "preparado"
        } catch {
            if (-not $opPersisted) {
                Remove-Item -LiteralPath $newAppDir -Recurse -Force -ErrorAction SilentlyContinue
                if (-not [string]::IsNullOrWhiteSpace($opDir)) { Remove-Item -LiteralPath $opDir -Recurse -Force -ErrorAction SilentlyContinue }
            }
            throw
        }

        # --- Base de datos ---
        if (-not $SkipDatabase) {
            Write-Step "Base de datos [$($script:DatabaseName)] en $ServerInstance"
            try {
                if (-not [bool]$op.baseNueva) { Close-DatabaseForMigration -State $state -StatePath $statePath }
                Save-OperationPhase -State $state -StatePath $statePath -Phase "migrando"
                if ([bool]$op.baseNueva) {
                    # La base se crea con un NOMBRE TEMPORAL ÚNICO (GUID) y un MARCADOR propio dentro de ella (propiedad
                    # extendida con el GUID de esta operación). La identidad se lee por ese nombre único en el mismo lote, se
                    # registra en el journal y solo después se renombra al nombre final si este no existe. La compensación solo
                    # elimina una base que lleve el marcador de esta operación y la identidad registrada.
                    $dbn = $script:DatabaseName
                    $tmpName = "$($dbn)_crea_" + [Guid]::NewGuid().ToString("N")
                    $markerGuid = [Guid]::NewGuid().ToString("D")
                    $createDbTarget = "[$tmpName]"
                    if (-not [string]::IsNullOrWhiteSpace($DataDirectory)) {
                        if ($DataDirectory -match "'") { throw "La ruta -DataDirectory ('$DataDirectory') no puede contener comillas simples." }
                        if (-not (Test-Path -LiteralPath $DataDirectory)) { New-Item -ItemType Directory -Path $DataDirectory -Force | Out-Null }
                        $resolvedDataDir = (Resolve-Path -LiteralPath $DataDirectory).Path
                        $mdfPath = Join-Path $resolvedDataDir "$dbn.mdf"
                        $ldfPath = Join-Path $resolvedDataDir "$($dbn)_log.ldf"
                        Write-Host "  Creando archivos físicos de [$dbn] en $resolvedDataDir..."
                        $createDbTarget = "[$tmpName] ON (NAME = N'$dbn', FILENAME = N'$mdfPath') LOG ON (NAME = N'$($dbn)_log', FILENAME = N'$ldfPath')"
                    }
                    $op["creacionBase"] = "iniciada"
                    $op["baseNombreTemporal"] = $tmpName
                    $op["baseMarcador"] = $markerGuid
                    Save-JsonFile -Path $statePath -Object $state
                    $createDbQuery = @"
SET NOCOUNT ON;
CREATE DATABASE $createDbTarget;
EXEC [$tmpName].sys.sp_addextendedproperty @name = N'GymInstalacionOperacion', @value = N'$markerGuid';
EXEC [$tmpName].sys.sp_addextendedproperty @name = N'GymOperacionInstalador', @value = N'$($op.marcaBase)|nivel=;fork=|';
DECLARE @id INT = DB_ID(N'$tmpName');
DECLARE @fg NVARCHAR(64), @dg NVARCHAR(64), @cd DATETIME;
SELECT @fg = LOWER(CAST(rs.family_guid AS NVARCHAR(64))), @dg = LOWER(CAST(rs.database_guid AS NVARCHAR(64))), @cd = d.create_date
FROM sys.databases d JOIN sys.database_recovery_status rs ON rs.database_id = d.database_id WHERE d.database_id = @id;
IF @id IS NULL OR @fg IS NULL OR @dg IS NULL OR @cd IS NULL
    THROW 51012, N'No se pudo leer la identidad de la base temporal recién creada.', 1;
PRINT N'GYM_CREATED_DB=' + @fg + N'|' + @dg + N'|' + CONVERT(NVARCHAR(30), @cd, 126);
"@
                    $identRx = '^\s*GYM_CREATED_DB=([0-9a-f\-]{36})\|([0-9a-f\-]{36})\|(\S+)\s*$'
                    $createOut = Invoke-GymLockedScript -Connection $script:MigrationLock -Query $createDbQuery -Description "Creación de la base temporal [$tmpName]"
                    $identLine = @($createOut) | Where-Object { $_ -match $identRx } | Select-Object -Last 1
                    if (-not $identLine) { throw "La creación de la base no devolvió su identidad (GYM_CREATED_DB) en el mismo lote." }
                    $identMatch = [regex]::Match($identLine, $identRx)
                    $ident = [ordered]@{}
                    $ident["familyGuid"] = $identMatch.Groups[1].Value
                    $ident["databaseGuid"] = $identMatch.Groups[2].Value
                    $ident["createDate"] = $identMatch.Groups[3].Value
                    $ident["nombre"] = $tmpName
                    $ident["origen"] = "nombre_temporal_unico"
                    $ident["creadaUtc"] = Get-UtcStamp
                    $op["baseCreadaIdentidad"] = $ident
                    $op["creacionBase"] = "creada_temporal"
                    Save-JsonFile -Path $statePath -Object $state
                    Invoke-TestCrashPoint "base_temporal"
                    # Renombrado al nombre final SOLO si no existe; create_date se relee por database_id (no por nombre).
                    $renameQuery = @"
SET NOCOUNT ON;
DECLARE @id INT = DB_ID(N'$tmpName');
IF @id IS NULL THROW 51013, N'La base temporal creada por esta operación ya no existe.', 1;
IF DB_ID(N'$dbn') IS NOT NULL THROW 51014, N'Ya existe una base con el nombre final; no se renombra la base temporal de esta operación.', 1;
ALTER DATABASE [$tmpName] MODIFY NAME = [$dbn];
DECLARE @cd DATETIME = (SELECT create_date FROM sys.databases WHERE database_id = @id AND name = N'$dbn');
IF @cd IS NULL THROW 51015, N'No se pudo confirmar el renombrado de la base temporal.', 1;
PRINT N'GYM_RENAMED_DB=' + CONVERT(NVARCHAR(30), @cd, 126);
"@
                    $renOut = Invoke-GymLockedScript -Connection $script:MigrationLock -Query $renameQuery -Description "Renombrado de la base temporal a [$dbn]"
                    $renLine = @($renOut) | Where-Object { $_ -match '^\s*GYM_RENAMED_DB=(\S+)\s*$' } | Select-Object -Last 1
                    if (-not $renLine) { throw "El renombrado de la base temporal no se confirmó (GYM_RENAMED_DB)." }
                    $ident["createDate"] = [regex]::Match($renLine, '^\s*GYM_RENAMED_DB=(\S+)\s*$').Groups[1].Value
                    $ident["nombre"] = $dbn
                    $op["creacionBase"] = "hecha"
                    Save-JsonFile -Path $statePath -Object $state
                    Write-Host "  [journal] Base creada por esta operación registrada (family_guid $($ident.familyGuid); marcador $markerGuid)." -ForegroundColor DarkCyan
                    Invoke-TestCrashPoint "base_creada"
                    Write-Host "  Creando esquema desde database\SistemaGimnasio.sql..."
                    [void](Invoke-GymLockedScript -Connection $script:MigrationLock -InputFile (Join-Path $packageRoot "database\SistemaGimnasio.sql") -Description "Creación de esquema inicial")
                    $actualInfo["baseCreada"] = $true
                }
                $appliedMigrations = Invoke-Migrations -PackageRoot $packageRoot
                $actualInfo["migracionesAplicadas"] = @($appliedMigrations)
                $final["detalleHistorial"] = "Migraciones: " + (@($appliedMigrations) -join ",")
                Write-Host "  [OK] Migraciones aplicadas (idempotentes): $(@($appliedMigrations) -join ', ')" -ForegroundColor Green
                if (-not [string]::IsNullOrWhiteSpace($AppSqlUser)) {
                    Write-Host "  Aplicando privilegios mínimos (rl_GymAppRuntime) a [$AppSqlUser]..."
                    [void](Invoke-GymLockedScript -Connection $script:MigrationLock -Database $script:DatabaseName -InputFile (Join-Path $packageRoot "scripts\Configure-SqlLeastPrivilege.sql") -Variables @{ AppSqlUser = $AppSqlUser } -Description "Configure-SqlLeastPrivilege.sql")
                    Write-Host "  [OK] rl_GymAppRuntime configurado para [$AppSqlUser]" -ForegroundColor Green
                }
                # Contenido tal como queda tras migrar, anotado antes de abrir la base: desde aquí toda diferencia es de otro.
                Set-OperationMark -Op $op
                if ([bool]$op.accesoRestringido) { Set-DatabaseAccess -State $state -StatePath $statePath -Access "MULTI_USER" }
                Set-GymDatabaseUpdateMark -Connection $script:MigrationLock -Database $script:DatabaseName
                Save-OperationPhase -State $state -StatePath $statePath -Phase "base_migrada"
            } catch {
                $failure = $_.Exception.Message
                Write-Host "  [ERROR] $failure" -ForegroundColor Red
                $touched = Test-OperationTouchedSql $op
                if ($touched) { Write-Host "  Compensando: restauración de la base desde el respaldo previo a la migración..." -ForegroundColor Yellow }
                Undo-Operation -State $state -StatePath $statePath -InstallRootPath $InstallRoot -AppDir $appDir -HistoryAction $action -HistoryResult "FALLO" -HistoryDetail $failure
                if (-not $touched) { throw "Instalación cancelada antes de migrar: la base y la aplicación activa no se modificaron. Detalle: $failure" }
                throw "Migración fallida; la base se restauró al estado previo y la aplicación activa no se modificó. Detalle: $failure"
            }
        }

        # --- Activación: cada renombrado se registra (iniciado/hecho) ---
        Write-Step "Activación de la versión $newVersion"
        try {
            Save-OperationPhase -State $state -StatePath $statePath -Phase "activando_app"
            Invoke-OperationMoves -State $state -StatePath $statePath
            Save-OperationPhase -State $state -StatePath $statePath -Phase "app_activada"
        } catch {
            $actFailure = $_.Exception.Message
            Write-Host "  [ERROR] Falló la activación de la versión ${newVersion}: $actFailure" -ForegroundColor Red
            Write-Host "  Compensando carpetas y base de datos al estado previo..." -ForegroundColor Yellow
            Undo-Operation -State $state -StatePath $statePath -InstallRootPath $InstallRoot -AppDir $appDir -HistoryAction $action -HistoryResult "FALLO" -HistoryDetail "Fallo al activar archivos; app y base compensadas al estado previo. Detalle: $actFailure"
            throw "Activación fallida; la base y las carpetas fueron compensadas al estado previo. Detalle: $actFailure"
        }

        # --- Confirmación (y solo después limpieza) ---
        Complete-Operation -State $state -StatePath $statePath -InstallRootPath $InstallRoot -AppDir $appDir -Via "normal"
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
    if ($null -ne $script:PackageStream) {
        try { $script:PackageStream.Dispose() } catch { Write-Warning "No se pudo cerrar el paquete: $($_.Exception.Message)" }
        $script:PackageStream = $null
    }
    Exit-MigrationLock
    try {
        Exit-InstallRootLock
    } catch {
        Write-Host "[ERROR] No se pudo liberar la exclusión entre procesos: $($_.Exception.Message)" -ForegroundColor Red
        $script:ExitCode = 1
    }
    if ($script:TranscriptStarted) {
        try {
            Stop-Transcript | Out-Null
        } catch {
            Write-Warning "No se pudo cerrar la transcripción: $($_.Exception.Message)"
        }
        if (-not [string]::IsNullOrWhiteSpace($script:TranscriptPath) -and (Test-Path -LiteralPath $script:TranscriptPath)) {
            try {
                Set-GymOwnerAdministrators -Path $script:TranscriptPath
            } catch {
                Write-Warning "No se pudo fijar el propietario Administradores en '$($script:TranscriptPath)': $($_.Exception.Message)"
            }
        }
    }
}
exit $script:ExitCode
