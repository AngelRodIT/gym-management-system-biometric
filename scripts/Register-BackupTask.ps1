<#
.SYNOPSIS
    Registra la tarea programada de Windows que ejecuta el respaldo verificado diario y alerta al responsable si falla.
.DESCRIPTION
    Construye y (salvo -WhatIf) registra una tarea del Programador de tareas que ejecuta scripts/Backup-Database.ps1 con:
      -RequireRestrictedAcl y -AllowedAclPrincipals (lista blanca: SYSTEM, Administradores y cuentas de servicio)
      -StatusPath   (JSON de estado OK/FAILED para monitorear la antiguedad del ultimo respaldo verificado)
      -LogPath      (bitacora UTC)
      -AlertScriptPath (scripts/Send-BackupAlert.ps1 por defecto: bandeja local y correo opcional)
    Ademas, antes de registrar:
      - Registra el origen de eventos GymSystemBackup (Event ID 1000 = exito, 1001 = fallo) en el log Application.
      - Crea el directorio de respaldos y le aplica la ACL restringida con scripts/Set-BackupDirectoryAcl.ps1.
    Con -WhatIf no modifica nada (ni tarea, ni directorio, ni ACL, ni Visor de eventos): imprime la definicion completa
    de la tarea (TASK_PLAN_*) para revision. Requiere PowerShell como Administrador para el registro real.
.PARAMETER TaskName
    Nombre de la tarea (por defecto 'GymSystem-RespaldoDiario').
.PARAMETER TaskPath
    Carpeta de la tarea en el Programador (por defecto '\GymSystem\').
.PARAMETER DailyAt
    Hora diaria de ejecucion HH:mm (por defecto 23:15). Determina el RPO maximo teorico (24 h con un respaldo diario).
.PARAMETER RunAsAccount
    Cuenta que ejecuta la tarea (por defecto 'NT AUTHORITY\SYSTEM'). Para una cuenta dedicada sin contrasena guardada
    use una gMSA ('DOMINIO\cuenta$'); este script no acepta ni almacena contrasenas.
.PARAMETER SqlServiceAccount
    Cuenta del servicio SQL Server que escribe el .bak (por defecto 'NT SERVICE\MSSQL$SQLEXPRESS01').
.PARAMETER NoSqlServiceAccount
    No agrega la cuenta del servicio SQL a la lista blanca (p. ej. LocalDB, que se ejecuta con la cuenta del usuario).
.PARAMETER SqlcmdPath
    Ruta explicita opcional a sqlcmd.exe que se pasa a Backup-Database.ps1.
.PARAMETER AlertConfigPath
    Configuracion del notificador fuera del repositorio (se pasa como -AlertConfigPath).
.PARAMETER SkipAcl
    No aplica la ACL al directorio (solo para entornos donde la ACL se administra por GPO); la tarea seguira usando
    -RequireRestrictedAcl, por lo que fallara si el destino no cumple.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Register-BackupTask.ps1 -BackupDirectory D:\Backups\Gym -WhatIf
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Register-BackupTask.ps1 -BackupDirectory D:\Backups\Gym -LogDirectory D:\Backups\Logs
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true)]
    [string]$BackupDirectory,
    [string]$LogDirectory = "",
    [string]$ServerInstance = ".\SQLEXPRESS01",
    [int]$RetentionDays = 14,
    [string]$TaskName = "GymSystem-RespaldoDiario",
    [string]$TaskPath = "\GymSystem\",
    [string]$DailyAt = "23:15",
    [string]$RunAsAccount = "NT AUTHORITY\SYSTEM",
    [string]$SqlServiceAccount = 'NT SERVICE\MSSQL$SQLEXPRESS01',
    [string]$SqlcmdPath = "",
    [string]$AlertScriptPath = "",
    [string]$AlertConfigPath = "",
    [int]$ExecutionTimeLimitMinutes = 60,
    [switch]$NoSqlServiceAccount,
    [switch]$SkipAcl
)

$ErrorActionPreference = "Stop"

$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$backupScript = Join-Path $scriptDir "Backup-Database.ps1"
$aclScript = Join-Path $scriptDir "Set-BackupDirectoryAcl.ps1"
if ([string]::IsNullOrWhiteSpace($AlertScriptPath)) { $AlertScriptPath = Join-Path $scriptDir "Send-BackupAlert.ps1" }

foreach ($required in @($backupScript, $aclScript, $AlertScriptPath)) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
        throw "No se encontro el script requerido '$required'."
    }
}
if ($RetentionDays -lt 1) { throw "-RetentionDays debe ser >= 1." }
if ($BackupDirectory -match '[''"]') { throw "-BackupDirectory no debe contener comillas." }
$atTime = [datetime]::MinValue
if (-not [datetime]::TryParseExact($DailyAt, "HH:mm", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$atTime)) {
    throw "-DailyAt debe tener formato HH:mm (recibido '$DailyAt')."
}
if (-not $TaskPath.StartsWith("\")) { $TaskPath = "\" + $TaskPath }
if (-not $TaskPath.EndsWith("\")) { $TaskPath = $TaskPath + "\" }

$BackupDirectory = [System.IO.Path]::GetFullPath($BackupDirectory)
if ([string]::IsNullOrWhiteSpace($LogDirectory)) { $LogDirectory = Join-Path $BackupDirectory "_estado" }
$LogDirectory = [System.IO.Path]::GetFullPath($LogDirectory)
$logPath = Join-Path $LogDirectory "gym-backup.log"
$statusPath = Join-Path $LogDirectory "gym-backup-status.json"

$serviceAccounts = @()
if (-not $NoSqlServiceAccount -and -not [string]::IsNullOrWhiteSpace($SqlServiceAccount)) { $serviceAccounts += $SqlServiceAccount }
$runAsIsBuiltin = $RunAsAccount -match '^(NT AUTHORITY\\SYSTEM|SYSTEM|S-1-5-18)$'
if (-not $runAsIsBuiltin) { $serviceAccounts += $RunAsAccount }
$allowedArg = ($serviceAccounts -join ';')

function Format-TaskArg {
    param([string]$Value)
    return '"' + $Value + '"'
}

$argParts = @(
    "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
    "-File", (Format-TaskArg $backupScript),
    "-ServerInstance", (Format-TaskArg $ServerInstance),
    "-BackupDirectory", (Format-TaskArg $BackupDirectory),
    "-RetentionDays", "$RetentionDays",
    "-RequireRestrictedAcl",
    "-LogPath", (Format-TaskArg $logPath),
    "-StatusPath", (Format-TaskArg $statusPath),
    "-AlertScriptPath", (Format-TaskArg $AlertScriptPath)
)
if (-not [string]::IsNullOrWhiteSpace($allowedArg)) { $argParts += @("-AllowedAclPrincipals", (Format-TaskArg $allowedArg)) }
if (-not [string]::IsNullOrWhiteSpace($AlertConfigPath)) { $argParts += @("-AlertConfigPath", (Format-TaskArg $AlertConfigPath)) }
if (-not [string]::IsNullOrWhiteSpace($SqlcmdPath)) { $argParts += @("-SqlcmdPath", (Format-TaskArg $SqlcmdPath)) }
$taskArguments = $argParts -join " "

Write-Host "====================================================" -ForegroundColor Cyan
Write-Host " Gym System - Registro de tarea programada de respaldo" -ForegroundColor Cyan
Write-Host "====================================================" -ForegroundColor Cyan
Write-Host "TASK_PLAN_NAME=$TaskPath$TaskName"
Write-Host "TASK_PLAN_TRIGGER=Daily $DailyAt"
Write-Host "TASK_PLAN_RUNAS=$RunAsAccount"
Write-Host "TASK_PLAN_EXECUTE=powershell.exe"
Write-Host "TASK_PLAN_ARGUMENTS=$taskArguments"
Write-Host "TASK_PLAN_TIMELIMIT_MIN=$ExecutionTimeLimitMinutes"
Write-Host "TASK_PLAN_EVENTLOG=Application/GymSystemBackup (1000 OK, 1001 FALLO)"
Write-Host "TASK_PLAN_ACL=$(if ($SkipAcl) { 'omitida (-SkipAcl)' } else { 'SYSTEM; Administradores; ' + $allowedArg })"

# Objetos de definicion (no modifican el sistema; validos tambien en -WhatIf)
$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $taskArguments -WorkingDirectory $scriptDir
$trigger = New-ScheduledTaskTrigger -Daily -At $atTime
if ($runAsIsBuiltin) {
    $principal = New-ScheduledTaskPrincipal -UserId "NT AUTHORITY\SYSTEM" -LogonType ServiceAccount -RunLevel Highest
} elseif ($RunAsAccount.EndsWith('$')) {
    $principal = New-ScheduledTaskPrincipal -UserId $RunAsAccount -LogonType Password -RunLevel Highest
} else {
    $principal = New-ScheduledTaskPrincipal -UserId $RunAsAccount -LogonType S4U -RunLevel Highest
}
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes $ExecutionTimeLimitMinutes) -MultipleInstances IgnoreNew

$applied = $false
if ($PSCmdlet.ShouldProcess("Application/GymSystemBackup", "Registrar origen de eventos")) {
    if (-not [System.Diagnostics.EventLog]::SourceExists("GymSystemBackup")) {
        [System.Diagnostics.EventLog]::CreateEventSource("GymSystemBackup", "Application")
    }
}

if (-not $SkipAcl) {
    if ($PSCmdlet.ShouldProcess($BackupDirectory, "Crear directorio y aplicar ACL restringida")) {
        $null = & $aclScript -Path $BackupDirectory -ServiceAccount $serviceAccounts -CreateIfMissing
    }
}

if ($PSCmdlet.ShouldProcess($LogDirectory, "Crear directorio de bitacora y estado")) {
    if (-not (Test-Path -LiteralPath $LogDirectory)) {
        New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
    }
}

if ($PSCmdlet.ShouldProcess("$TaskPath$TaskName", "Registrar tarea programada diaria $DailyAt")) {
    $task = Register-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description "Respaldo verificado diario de SistemaGimnasio con alerta al responsable ante fallo (Docs/OPERATIONS.md)." -Force
    $applied = $true
    Write-Host "TASK_REGISTERED=$($task.TaskPath)$($task.TaskName)" -ForegroundColor Green
} else {
    Write-Host "TASK_WHATIF=NO_CHANGES (no se registro la tarea, ni se modifico ACL, directorio o Visor de eventos)" -ForegroundColor Gray
}

return [PSCustomObject]@{
    TaskName      = $TaskName
    TaskPath      = $TaskPath
    Arguments     = $taskArguments
    StatusPath    = $statusPath
    LogPath       = $logPath
    Registered    = $applied
    AllowedAcl    = $allowedArg
}
