<#
.SYNOPSIS
    Script seguro de PowerShell para automatización de respaldos verificados, alertas y gestión de retención.
.DESCRIPTION
    Ejecuta el respaldo completo de la base de datos SistemaGimnasio mediante sqlcmd con -b y
    scripts/backup-database.sql (que ejecuta BACKUP DATABASE WITH CHECKSUM y RESTORE VERIFYONLY).
    La política de retención únicamente se aplica si sqlcmd existe, finaliza con código 0,
    confirma los marcadores BACKUP_VERIFIED=OK y BACKUP_FILE, y el archivo .bak existe en disco
    con tamaño mayor a cero. Cualquier fallo previo a la retención detiene la tarea con código de salida != 0,
    conserva todas las copias anteriores y dispara alertas operativas (Event Log y script opcional); si un fallo
    ocurre durante la depuración por retención, la alerta informa con exactitud qué copias se eliminaron y cuáles permanecieron en disco.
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
    Si se especifica, falla de forma cerrada antes del respaldo cuando no se puede inspeccionar la ACL NTFS
    (error de Get-Acl) o cuando el directorio de destino concede permisos Allow a grupos amplios
    (Everyone, BUILTIN\Users o Authenticated Users).
.PARAMETER AllowedAclPrincipals
    Lista blanca opcional de cuentas de servicio autorizadas en el directorio de destino (nombres o SIDs, separados por ';').
    Si se especifica, ademas de SYSTEM (S-1-5-18) y Administradores (S-1-5-32-544) solo esas cuentas pueden tener ACE Allow;
    cualquier otro principal (o la herencia habilitada) se trata como ACL insegura. Con -RequireRestrictedAcl falla de forma
    cerrada antes del respaldo. La ACL puede aplicarse con scripts/Set-BackupDirectoryAcl.ps1.
.PARAMETER StatusPath
    Ruta opcional de un archivo JSON de estado (OK/FAILED, fecha UTC, archivo, bytes, duracion, detalle) que se reescribe
    en cada corrida real (no en -WhatIf). Permite monitorear la antiguedad del ultimo respaldo verificado (RPO).
.PARAMETER AlertConfigPath
    Ruta opcional a la configuracion del notificador (JSON fuera del repositorio). Si se indica, se entrega al script
    de -AlertScriptPath como -ConfigPath.
.PARAMETER AlertFallbackOutboxDirectory
    Ruta absoluta opcional para la bandeja local de reserva del notificador (sustituye a %ProgramData%\GymSystem\BackupAlerts).
    Si se indica, se entrega a -AlertScriptPath como -FallbackOutboxDirectory; si el script de alerta no admite ese
    parametro, no se invoca para evitar escribir en la bandeja real del equipo.
.PARAMETER TaskAccount
    Cuenta (nombre o SID) con la que corre la tarea programada. Si se indica, se entrega al script de -AlertScriptPath
    como -TaskAccount para que acepte la bandeja concedida a esa cuenta (necesario con S4U y cuentas sin '$').
    Register-BackupTask.ps1 la fija automaticamente cuando -RunAsAccount no es SYSTEM.
.PARAMETER SkipRetention
    Si se especifica, omite la fase de depuración por retención tras verificar el respaldo y conserva todas las copias
    anteriores intactas (útil para respaldos previos a migración o respaldos de seguridad en reversión).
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
    [switch]$RequireRestrictedAcl,
    [string[]]$AllowedAclPrincipals = @(),
    [string]$StatusPath = "",
    [string]$AlertConfigPath = "",
    [string]$AlertFallbackOutboxDirectory = "",
    [string]$TaskAccount = "",
    [switch]$SkipRetention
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

function Write-BackupStatus {
    param(
        [string]$Status,
        [string]$Detail,
        [string]$BackupFile = $null,
        [long]$BackupBytes = 0,
        [double]$ElapsedSeconds = 0,
        [int]$DeletedCount = 0,
        [string]$RetentionStatus = ""
    )
    if ([string]::IsNullOrWhiteSpace($StatusPath) -or $WhatIfPreference) {
        return
    }
    try {
        $statusParent = Split-Path -Parent $StatusPath
        if (-not [string]::IsNullOrWhiteSpace($statusParent) -and -not (Test-Path -LiteralPath $statusParent)) {
            New-Item -ItemType Directory -Path $statusParent -Force | Out-Null
        }
        $statusObj = [ordered]@{
            status          = $Status
            timestampUtc    = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
            serverInstance  = $ServerInstance
            databaseName    = $DatabaseName
            backupDirectory = $BackupDirectory
            backupFile      = $BackupFile
            backupBytes     = $BackupBytes
            elapsedSeconds  = $ElapsedSeconds
            deletedCount    = $DeletedCount
            retentionStatus = $RetentionStatus
            detail          = $Detail
            computer        = $env:COMPUTERNAME
        }
        ($statusObj | ConvertTo-Json -Depth 3) | Set-Content -LiteralPath $StatusPath -Encoding UTF8
    } catch {
        Write-Warning "No se pudo escribir el archivo de estado '$StatusPath': $($_.Exception.Message)"
    }
}

function Send-BackupFailureAlert {
    param(
        [string]$FailureMessage,
        [string]$RetentionStatusSummary = "No se aplico retencion; las copias anteriores se conservaron intactas.",
        [string]$RetentionState = "INTACT"
    )
    if ($WhatIfPreference) {
        return
    }

    $utcNow = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    $subject = "[ALERTA RESPALDO] Fallo en respaldo de $DatabaseName ($ServerInstance)"
    $fullMessage = "Fecha UTC: $utcNow`r`nInstancia: $ServerInstance`r`nBase de datos: $DatabaseName`r`nDestino: $BackupDirectory`r`nDetalle: $FailureMessage`r`nEstado de copias y retencion: $RetentionStatusSummary"

    Write-BackupLog -Level "ERROR" -Message "$subject :: $FailureMessage :: $RetentionStatusSummary"
    Write-BackupEventLog -EntryType "Error" -EventId $script:EventIdFailure -Message $fullMessage
    Write-BackupStatus -Status "FAILED" -Detail $FailureMessage -RetentionStatus $RetentionStatusSummary

    if (-not [string]::IsNullOrWhiteSpace($AlertScriptPath) -and (Test-Path -LiteralPath $AlertScriptPath -PathType Leaf)) {
        try {
            Write-Host "  Invocando script de alerta '$AlertScriptPath'..." -ForegroundColor Yellow
            $alertArgs = @{
                Subject        = $subject
                Message        = $fullMessage
                ServerInstance = $ServerInstance
                DatabaseName   = $DatabaseName
                TimestampUtc   = $utcNow
            }
            if (-not [string]::IsNullOrWhiteSpace($AlertConfigPath)) {
                $alertArgs['ConfigPath'] = $AlertConfigPath
            }
            $alertCmdInfo = Get-Command -Name $AlertScriptPath -ErrorAction SilentlyContinue
            if ($null -ne $alertCmdInfo -and $null -ne $alertCmdInfo.Parameters -and $alertCmdInfo.Parameters.ContainsKey('RetentionState')) {
                $alertArgs['RetentionState'] = $RetentionState
            }
            if (-not [string]::IsNullOrWhiteSpace($AlertFallbackOutboxDirectory)) {
                if ($null -ne $alertCmdInfo -and $null -ne $alertCmdInfo.Parameters -and $alertCmdInfo.Parameters.ContainsKey('FallbackOutboxDirectory')) {
                    $alertArgs['FallbackOutboxDirectory'] = $AlertFallbackOutboxDirectory
                } else {
                    Write-Warning "El script de alerta '$AlertScriptPath' no admite -FallbackOutboxDirectory; se omite su invocación para no escribir en la bandeja de reserva real del equipo."
                    Write-BackupLog -Level "WARN" -Message "Script de alerta '$AlertScriptPath' omitido: no admite -FallbackOutboxDirectory."
                    return
                }
            }
            if (-not [string]::IsNullOrWhiteSpace($TaskAccount)) {
                if ($null -ne $alertCmdInfo -and $null -ne $alertCmdInfo.Parameters -and $alertCmdInfo.Parameters.ContainsKey('TaskAccount')) {
                    $alertArgs['TaskAccount'] = $TaskAccount
                } else {
                    Write-BackupLog -Level "WARN" -Message "El script de alerta '$AlertScriptPath' no admite -TaskAccount; se invoca sin la cuenta de la tarea."
                }
            }
            $global:LASTEXITCODE = 0
            & $AlertScriptPath @alertArgs
            if ($LASTEXITCODE -ne 0) {
                Write-Warning "El script de alerta '$AlertScriptPath' terminó con código $LASTEXITCODE (la alerta local puede haberse entregado parcialmente)."
                Write-BackupLog -Level "WARN" -Message "Script de alerta '$AlertScriptPath' terminó con código $LASTEXITCODE."
            }
        } catch {
            Write-Warning "El script de alerta '$AlertScriptPath' falló al notificar: $($_.Exception.Message)"
            Write-BackupLog -Level "WARN" -Message "Fallo al ejecutar script de alerta '$AlertScriptPath': $($_.Exception.Message)"
        }
    }
}

function Resolve-BackupAbsolutePath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $trimmed = $Path.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmed)) {
        throw "La ruta proporcionada está vacía."
    }

    $currentLocation = $ExecutionContext.SessionState.Path.CurrentLocation
    $inFileSystem = ($null -ne $currentLocation -and $null -ne $currentLocation.Provider -and $currentLocation.Provider.Name -eq "FileSystem")

    $fsLocation = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation
    $fsBase = if ($null -ne $fsLocation -and -not [string]::IsNullOrWhiteSpace($fsLocation.ProviderPath)) {
        $fsLocation.ProviderPath
    } else {
        $null
    }

    $isProviderQualified = $ExecutionContext.SessionState.Path.IsProviderQualified($trimmed)
    $hasExplicitDrive = (-not $isProviderQualified) -and ($trimmed -match '^[^\\/:]+:')
    $isRelativeWithoutProviderOrDrive = (-not $isProviderQualified) -and
                                        (-not $hasExplicitDrive) -and
                                        ($trimmed -notmatch '^[\\/]') -and
                                        ($trimmed -notmatch '^~(?:$|[\\/])')

    if ((-not $inFileSystem) -and $isRelativeWithoutProviderOrDrive) {
        # Solo cuando la sesión está fuera de FileSystem (p. ej. HKLM:\SOFTWARE) y la ruta es relativa
        # sin proveedor ni unidad (.\x, x, ..\x), resolver contra CurrentFileSystemLocation.
        if ([string]::IsNullOrWhiteSpace($fsBase)) {
            throw "No se pudo determinar la ubicación actual del proveedor FileSystem para resolver la ruta relativa '$Path'."
        }
        $providerPath = [System.IO.Path]::Combine($fsBase, $trimmed)
    } else {
        # En sesión FileSystem o ante rutas con '\' inicial, '~', PSDrives (p. ej. Gym: con raíz personalizada),
        # unidades, UNC o prefijo explícito (FileSystem:: / proveedores ajenos), delegar en PowerShell.
        $provider = $null
        $drive = $null
        $providerPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
            $trimmed,
            [ref]$provider,
            [ref]$drive
        )

        if ($null -eq $provider -or $provider.Name -ne "FileSystem") {
            $provName = if ($null -ne $provider) { $provider.Name } else { "desconocido" }
            throw "La ruta '$Path' no pertenece al proveedor FileSystem (proveedor: $provName)."
        }

        if ([string]::IsNullOrWhiteSpace($providerPath)) {
            throw "No se pudo resolver la ruta '$Path' a una ruta del sistema de archivos."
        }

        # Si el prefijo explícito FileSystem:: acompañaba una ruta relativa (p. ej. FileSystem::.\rel),
        # resolverla contra CurrentFileSystemLocation y no contra [Environment]::CurrentDirectory.
        if (-not [System.IO.Path]::IsPathRooted($providerPath)) {
            if ([string]::IsNullOrWhiteSpace($fsBase)) {
                throw "No se pudo determinar la ubicación actual del proveedor FileSystem para resolver la ruta '$Path'."
            }
            $providerPath = [System.IO.Path]::Combine($fsBase, $providerPath)
        }
    }

    $fullPath = [System.IO.Path]::GetFullPath($providerPath)

    if (Test-Path -LiteralPath "FileSystem::$fullPath") {
        $resolvedProviderPath = (Resolve-Path -LiteralPath "FileSystem::$fullPath").ProviderPath
        if (-not [string]::IsNullOrWhiteSpace($resolvedProviderPath)) {
            $fullPath = [System.IO.Path]::GetFullPath($resolvedProviderPath)
        }
    }

    if ($fullPath.Length -gt 3) {
        $fullPath = $fullPath.TrimEnd('\', '/')
    }

    return $fullPath
}

function Test-BackupDirectoryAcl {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [string[]]$AllowlistSids = @()
    )
    $broadSids = @{
        "S-1-1-0"      = "Everyone (S-1-1-0)"
        "S-1-5-32-545" = "BUILTIN\Users (S-1-5-32-545)"
        "S-1-5-11"     = "Authenticated Users (S-1-5-11)"
    }

    $detected = New-Object System.Collections.Generic.List[string]
    $notAllowed = New-Object System.Collections.Generic.List[string]
    $useAllowlist = (@($AllowlistSids).Count -gt 0)
    try {
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        if ($null -eq $acl -or $null -eq $acl.Access) {
            throw "Get-Acl no devolvió reglas de acceso NTFS válidas para '$Path'."
        }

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
                if ($useAllowlist -and ($AllowlistSids -notcontains $sidValue)) {
                    $naLabel = "$($rule.IdentityReference.Value) ($sidValue) [$($rule.FileSystemRights)]"
                    if (-not $notAllowed.Contains($naLabel)) {
                        $notAllowed.Add($naLabel)
                    }
                }
            } catch {
                if ($useAllowlist) {
                    $notAllowed.Add("$($rule.IdentityReference.Value) [SID no resoluble]")
                }
                continue
            }
        }

        if ($useAllowlist -and -not [bool]$acl.AreAccessRulesProtected) {
            $notAllowed.Add("herencia de permisos habilitada en el directorio")
        }

        if ($useAllowlist) {
            $trustedDirOwners = @("S-1-5-18", "S-1-5-32-544")
            try {
                $dirOwnerSid = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
                if ($trustedDirOwners -notcontains $dirOwnerSid) {
                    $notAllowed.Add("propietario no permitido en el directorio: $($acl.Owner) ($dirOwnerSid)")
                }
            } catch {
                $notAllowed.Add("propietario del directorio no resoluble ($($acl.Owner))")
            }

            # Archivos y subcarpetas del destino (p. ej. un .bak con lectura explicita o propietario ajeno)
            foreach ($child in @(Get-ChildItem -LiteralPath $Path -Recurse -Force -ErrorAction Stop)) {
                $childAcl = Get-Acl -LiteralPath $child.FullName -ErrorAction Stop
                if ($null -eq $childAcl -or $null -eq $childAcl.Access) {
                    $notAllowed.Add("$($child.Name) [ACL ilegible]")
                    continue
                }
                try {
                    $childOwnerSid = $childAcl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
                    if ($AllowlistSids -notcontains $childOwnerSid) {
                        $ownerLabel = "$($child.Name): propietario no permitido $($childAcl.Owner) ($childOwnerSid)"
                        if (-not $notAllowed.Contains($ownerLabel)) {
                            $notAllowed.Add($ownerLabel)
                        }
                    }
                } catch {
                    $notAllowed.Add("$($child.Name): propietario no resoluble ($($childAcl.Owner))")
                }
                foreach ($childRule in $childAcl.Access) {
                    if ($childRule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }
                    try {
                        $childSid = $childRule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
                    } catch {
                        $notAllowed.Add("$($child.Name): $($childRule.IdentityReference.Value) [SID no resoluble]")
                        continue
                    }
                    if ($AllowlistSids -notcontains $childSid) {
                        $childLabel = "$($child.Name): $($childRule.IdentityReference.Value) ($childSid) [$($childRule.FileSystemRights)]"
                        if (-not $notAllowed.Contains($childLabel)) {
                            $notAllowed.Add($childLabel)
                        }
                    }
                }
            }
        }

        return [PSCustomObject]@{
            InspectionSucceeded = $true
            BroadPrincipals     = @($detected)
            NotAllowed          = @($notAllowed)
            ErrorMessage        = $null
        }
    } catch {
        return [PSCustomObject]@{
            InspectionSucceeded = $false
            BroadPrincipals     = @()
            NotAllowed          = @()
            ErrorMessage        = $_.Exception.Message
        }
    }
}

Write-Host "====================================================" -ForegroundColor Cyan
Write-Host " Gym System - Operación Segura de Respaldo y Retención" -ForegroundColor Cyan
Write-Host " Instancia:  $ServerInstance" -ForegroundColor Cyan
Write-Host " Base Datos: $DatabaseName" -ForegroundColor Cyan
Write-Host " Retención:  $RetentionDays días" -ForegroundColor Cyan
Write-Host "====================================================" -ForegroundColor Cyan

$backupVerified = $false
$createdBackupPath = $null
$retentionAttempted = $false
$deletedBackups = New-Object System.Collections.Generic.List[string]
$failedRetentionBackups = New-Object System.Collections.Generic.List[string]

try {
    $initialLocation = if ($PWD -and $PWD.Provider -and $PWD.Provider.Name -eq "FileSystem" -and -not [string]::IsNullOrWhiteSpace($PWD.Path)) {
        $PWD.Path
    } else {
        $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.ProviderPath
    }

    if (-not [string]::IsNullOrWhiteSpace($LogPath)) {
        $rawLogPath = $LogPath
        try {
            $LogPath = Resolve-BackupAbsolutePath -Path $rawLogPath
        } catch {
            $LogPath = ""
            throw "La ruta especificada en -LogPath ('$rawLogPath') no tiene un formato válido: $($_.Exception.Message)"
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($StatusPath)) {
        $rawStatusPath = $StatusPath
        try {
            $StatusPath = Resolve-BackupAbsolutePath -Path $rawStatusPath
        } catch {
            $StatusPath = ""
            throw "La ruta especificada en -StatusPath ('$rawStatusPath') no tiene un formato válido: $($_.Exception.Message)"
        }
    }

    $aclAllowlistSids = @()
    $aclAllowlistAccounts = @()
    foreach ($entry in $AllowedAclPrincipals) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        foreach ($part in ($entry -split ';')) {
            if (-not [string]::IsNullOrWhiteSpace($part)) { $aclAllowlistAccounts += $part.Trim() }
        }
    }
    if ($aclAllowlistAccounts.Count -gt 0) {
        $aclAllowlistSids = @("S-1-5-18", "S-1-5-32-544")
        foreach ($acct in $aclAllowlistAccounts) {
            $acctRaw = if ($acct.StartsWith("*")) { $acct.Substring(1) } else { $acct }
            try {
                if ($acctRaw -match '^S-1-[0-9\-]+$') {
                    $aclAllowlistSids += (New-Object System.Security.Principal.SecurityIdentifier($acctRaw)).Value
                } else {
                    $aclAllowlistSids += (New-Object System.Security.Principal.NTAccount($acctRaw)).Translate([System.Security.Principal.SecurityIdentifier]).Value
                }
            } catch {
                throw "No se pudo resolver la cuenta '$acct' de -AllowedAclPrincipals a un SID: $($_.Exception.Message)"
            }
        }
    }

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

    if (-not [string]::IsNullOrWhiteSpace($AlertScriptPath)) {
        $rawAlertScriptPath = $AlertScriptPath
        try {
            $AlertScriptPath = Resolve-BackupAbsolutePath -Path $rawAlertScriptPath
        } catch {
            $AlertScriptPath = ""
            throw "La ruta especificada en -AlertScriptPath ('$rawAlertScriptPath') no tiene un formato válido: $($_.Exception.Message)"
        }
        if (-not (Test-Path -LiteralPath $AlertScriptPath -PathType Leaf)) {
            $missingAlertPath = $AlertScriptPath
            $AlertScriptPath = ""
            throw "No se encontró el script de alerta especificado en -AlertScriptPath ('$missingAlertPath')."
        }
    }

    # Resolver ruta de destino a ruta absoluta única con base en CurrentFileSystemLocation sin alterar el sistema de archivos
    $resolvedBackupDir = ""
    try {
        $resolvedBackupDir = Resolve-BackupAbsolutePath -Path $BackupDirectory
    } catch {
        throw "La ruta especificada en -BackupDirectory ('$BackupDirectory') no tiene un formato válido: $($_.Exception.Message)"
    }

    if (Test-Path -LiteralPath $resolvedBackupDir -PathType Leaf) {
        throw "La ruta especificada en -BackupDirectory ('$resolvedBackupDir') corresponde a un archivo existente y no a un directorio."
    }

    $BackupDirectory = $resolvedBackupDir

    # 2. Resolver ruta del script SQL de respaldo
    $scriptDir = $PSScriptRoot
    if (-not $scriptDir) { $scriptDir = $initialLocation }
    $sqlScriptPath = Join-Path $scriptDir "backup-database.sql"

    if (-not (Test-Path -LiteralPath $sqlScriptPath -PathType Leaf)) {
        throw "No se encontró el script SQL base en '$sqlScriptPath'."
    }

    # 3. Localizar sqlcmd en el sistema
    $sqlcmdExe = $null
    if (-not [string]::IsNullOrWhiteSpace($SqlcmdPath)) {
        try {
            $resolvedSqlcmdPath = Resolve-BackupAbsolutePath -Path $SqlcmdPath
        } catch {
            throw "La ruta especificada en -SqlcmdPath ('$SqlcmdPath') no tiene un formato válido: $($_.Exception.Message)"
        }
        if (-not (Test-Path -LiteralPath $resolvedSqlcmdPath -PathType Leaf)) {
            throw "No se encontró el ejecutable indicado en -SqlcmdPath ('$resolvedSqlcmdPath'). Se aborta antes de aplicar retención."
        }
        $sqlcmdExe = $resolvedSqlcmdPath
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

    # 4. Preparar argumentos para sqlcmd (siempre con -b para abortar en errores SQL y BackupFolder absoluto)
    $sqlcmdBackupFolderArg = $BackupDirectory -replace '\\$', '\\'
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
        $aclCheck = Test-BackupDirectoryAcl -Path $BackupDirectory -AllowlistSids $aclAllowlistSids
        if (-not $aclCheck.InspectionSucceeded) {
            $aclErrDetail = "No se pudo inspeccionar la ACL NTFS de '$BackupDirectory': $($aclCheck.ErrorMessage)"
            if ($RequireRestrictedAcl) {
                if ($WhatIfPreference) {
                    Write-Warning "[WhatIf] $aclErrDetail Con -RequireRestrictedAcl en ejecución real la tarea fallará de forma cerrada antes de respaldar o aplicar retención."
                } else {
                    throw "ERROR DE SEGURIDAD DE DESTINO: $aclErrDetail Con -RequireRestrictedAcl no se puede verificar el acceso restringido; se aborta antes de ejecutar respaldo o retención."
                }
            } else {
                Write-Warning "$aclErrDetail No se pudo confirmar el estado de las ACL NTFS."
            }
        } elseif ($aclCheck.BroadPrincipals.Count -gt 0) {
            $aclDetail = "El directorio de respaldo '$BackupDirectory' otorga permisos Allow amplios a: $($aclCheck.BroadPrincipals -join ', ')."
            if ($RequireRestrictedAcl) {
                if ($WhatIfPreference) {
                    Write-Warning "[WhatIf] $aclDetail Con -RequireRestrictedAcl en ejecución real la tarea fallará antes de respaldar o aplicar retención."
                } else {
                    throw "ERROR DE SEGURIDAD DE DESTINO: $aclDetail Restrinja las ACL NTFS (ver Docs/OPERATIONS.md). No se ejecutó respaldo ni retención."
                }
            } else {
                Write-Warning "$aclDetail Se recomienda restringir las ACL NTFS y activar -RequireRestrictedAcl (ver Docs/OPERATIONS.md)."
            }
        } elseif (@($aclCheck.NotAllowed).Count -gt 0) {
            $aclDetail = "El directorio de respaldo '$BackupDirectory' concede acceso fuera de la lista blanca (SYSTEM, Administradores y cuentas de servicio autorizadas): $($aclCheck.NotAllowed -join ', ')."
            if ($RequireRestrictedAcl) {
                if ($WhatIfPreference) {
                    Write-Warning "[WhatIf] $aclDetail Con -RequireRestrictedAcl en ejecución real la tarea fallará antes de respaldar o aplicar retención."
                } else {
                    throw "ERROR DE SEGURIDAD DE DESTINO: $aclDetail Aplique scripts/Set-BackupDirectoryAcl.ps1 (ver Docs/OPERATIONS.md). No se ejecutó respaldo ni retención."
                }
            } else {
                Write-Warning "$aclDetail Se recomienda aplicar scripts/Set-BackupDirectoryAcl.ps1 y activar -RequireRestrictedAcl."
            }
        } else {
            if ($aclAllowlistSids.Count -gt 0) {
                Write-Host "  [ACL OK] Solo SYSTEM, Administradores y cuentas de servicio autorizadas tienen acceso a '$BackupDirectory' (herencia deshabilitada)." -ForegroundColor Green
            } else {
                Write-Host "  [ACL OK] No se detectaron permisos Allow amplios (Everyone/Users/Authenticated Users) en '$BackupDirectory'." -ForegroundColor Green
            }
        }
    } else {
        Write-Host "  [ACL] El directorio '$BackupDirectory' aún no existe en disco; valide las ACL NTFS al crearlo (ver Docs/OPERATIONS.md)." -ForegroundColor Gray
    }

    # 6. Invocación de sqlcmd estrictamente condicionada a ShouldProcess y falla cerrada si falta sqlcmd o falla verificación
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
            $createdBackupPath = $createdBackupInfo.FullName
            if ($createdBackupInfo.Length -le 0) {
                throw "El archivo de respaldo generado ('$createdBackupPath') tiene tamaño 0 bytes. Se aborta antes de aplicar retención."
            }

            $expectedDirNorm = $BackupDirectory.TrimEnd('\')
            $actualDirNorm = [System.IO.Path]::GetFullPath($createdBackupInfo.DirectoryName).TrimEnd('\')
            if (-not $actualDirNorm.Equals($expectedDirNorm, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "El archivo de respaldo generado ('$createdBackupPath') no reside en el directorio esperado ('$BackupDirectory'). Se aborta antes de aplicar retención."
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
    if ($SkipRetention) {
        Write-Host "`n[Paso 2] Retención omitida explícitamente (-SkipRetention); todas las copias anteriores se conservan intactas." -ForegroundColor Gray
    } elseif (Test-Path -LiteralPath $BackupDirectory) {
        Write-Host "`n[Paso 2] Evaluando política de retención en '$BackupDirectory'..." -ForegroundColor Yellow
        if ($WhatIfPreference -and -not $backupVerified) {
            Write-Host "  [WhatIf] En ejecución real esta fase solo se ejecuta después de confirmar BACKUP DATABASE + RESTORE VERIFYONLY." -ForegroundColor Gray
        }

        $cutoffDate = (Get-Date).AddDays(-$RetentionDays)
        $oldBackups = @(Get-ChildItem -LiteralPath $BackupDirectory -Filter "${DatabaseName}_Full_*.bak" -File |
            Where-Object {
                $_.LastWriteTime -lt $cutoffDate -and
                (-not $createdBackupPath -or -not $_.FullName.Equals($createdBackupPath, [System.StringComparison]::OrdinalIgnoreCase))
            } |
            Sort-Object LastWriteTime, Name)

        if ($oldBackups.Count -gt 0) {
            foreach ($oldFile in $oldBackups) {
                if ($PSCmdlet.ShouldProcess($oldFile.FullName, "Eliminar respaldo obsoleto (antigüedad > $RetentionDays días)")) {
                    $retentionAttempted = $true
                    try {
                        Remove-Item -LiteralPath $oldFile.FullName -Force -ErrorAction Stop
                        $deletedBackups.Add($oldFile.Name)
                        $deletedCount++
                        Write-Host "  [ELIMINADO] $($oldFile.Name) (Fecha: $($oldFile.LastWriteTime))" -ForegroundColor DarkGray
                    } catch {
                        $removeErr = $_.Exception.Message
                        $failedRetentionBackups.Add("$($oldFile.Name) ($removeErr)")
                        throw "Error al eliminar el respaldo obsoleto '$($oldFile.Name)' durante la retención: $removeErr"
                    }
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
        Write-BackupStatus -Status "OK" -Detail $okMsg -BackupFile $createdBackupPath -BackupBytes $createdBackupBytes -ElapsedSeconds $elapsedSec -DeletedCount $deletedCount
    }

    Write-Host "`nOperación de gestión de respaldo completada." -ForegroundColor Cyan
} catch {
    $failureDetail = $_.Exception.Message
    $remainingFiles = @()
    $inventoryVerified = $false
    $inventoryError = $null
    if (-not [string]::IsNullOrWhiteSpace($BackupDirectory) -and (Test-Path -LiteralPath $BackupDirectory -PathType Container)) {
        try {
            $remainingFiles = @(Get-ChildItem -LiteralPath $BackupDirectory -Filter "${DatabaseName}_Full_*.bak" -File -ErrorAction Stop |
                Sort-Object LastWriteTime, Name |
                ForEach-Object { $_.Name })
            $inventoryVerified = $true
        } catch {
            $remainingFiles = @()
            $inventoryVerified = $false
            $inventoryError = $_.Exception.Message
        }
    }

    $retentionState = "INTACT"
    if (-not $retentionAttempted) {
        $retentionStatusSummary = "No se aplico retencion; las copias anteriores se conservaron intactas."
    } else {
        $deletedText = if ($deletedBackups.Count -gt 0) { $deletedBackups -join ", " } else { "ninguna" }
        $failedText = if ($failedRetentionBackups.Count -gt 0) { $failedRetentionBackups -join "; " } else { "ninguna" }
        $newBackupText = if ($backupVerified -and -not [string]::IsNullOrWhiteSpace($createdBackupPath)) {
            "verificado ($createdBackupPath)"
        } else {
            "no generado"
        }
        $remainingClause = if ($inventoryVerified) {
            $remainingText = if ($remainingFiles.Count -gt 0) { $remainingFiles -join ", " } else { "ninguna" }
            "Copias conservadas en disco ($($remainingFiles.Count)): $remainingText."
        } else {
            $invErrSuffix = if (-not [string]::IsNullOrWhiteSpace($inventoryError)) { " ($inventoryError)" } else { "" }
            "Copias conservadas en disco: inventario no verificado$invErrSuffix."
        }

        if ($deletedBackups.Count -gt 0) {
            $retentionState = "PARTIAL"
            $retentionStatusSummary = "Retencion aplicada parcialmente antes del fallo. Respaldo nuevo: $newBackupText. Copias eliminadas ($($deletedBackups.Count)): $deletedText. Fallo al eliminar ($($failedRetentionBackups.Count)): $failedText. $remainingClause"
        } else {
            $retentionStatusSummary = "Fallo durante la retencion sin eliminar copias obsoletas. Respaldo nuevo: $newBackupText. Copias eliminadas (0): ninguna. Fallo al eliminar ($($failedRetentionBackups.Count)): $failedText. $remainingClause"
        }
    }

    Write-Host "`n[ERROR CRÍTICO] La tarea de respaldo falló: $failureDetail" -ForegroundColor Red
    Write-Host "  $retentionStatusSummary" -ForegroundColor Yellow
    Send-BackupFailureAlert -FailureMessage $failureDetail -RetentionStatusSummary $retentionStatusSummary -RetentionState $retentionState
    throw
}
