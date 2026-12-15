<#
.SYNOPSIS
    Registra la tarea programada de Windows que ejecuta el respaldo verificado diario y alerta al responsable si falla.
.DESCRIPTION
    La tarea se ejecuta con privilegios (SYSTEM o una gMSA), por lo que NUNCA ejecuta los scripts del checkout:
      1. Valida que -InstallDirectory no se solape (ni coincida ni sea padre/subcarpeta) con -BackupDirectory,
         -LogDirectory ni con ninguna bandeja de alertas (configurada o de reserva).
      2. Instala (copia) Backup-Database.ps1, backup-database.sql, el notificador y su configuracion en un directorio
         protegido (-InstallDirectory, por defecto %ProgramFiles%\GymSystem\Backup) cuya DACL queda en
         SYSTEM y Administradores (control total) mas la cuenta de ejecucion (lectura/ejecucion), sin herencia
         y con propietario Administradores.
      3. Verifica que ni el codigo instalado, ni su directorio, ni powershell.exe, ni sqlcmd.exe (ni ninguna de sus
         carpetas superiores) sean modificables por cuentas distintas de SYSTEM, Administradores o TrustedInstaller,
         y que el propietario de cada ruta y de TODAS sus carpetas superiores sea SYSTEM, Administradores o
         TrustedInstaller. Si alguna ruta o propietario no es confiable, el registro FALLA con RUTA_NO_PROTEGIDA
         (codigo 1) y no se crea la tarea.
      4. Registra el origen de eventos GymSystemBackup (Event ID 1000 = exito, 1001 = fallo).
      5. Crea el directorio de respaldos y le aplica la ACL de lista blanca (scripts/Set-BackupDirectoryAcl.ps1),
         incluidos propietario, archivos y subcarpetas.
      6. Crea y protege la bandeja de alertas de reserva (%ProgramData%\GymSystem\BackupAlerts) y, si aplica, la
         bandeja definida en -AlertConfigPath: propietario Administradores, sin herencia, solo SYSTEM/Administradores
         (control total) y la cuenta de la tarea (Modificar/escritura).
      7. Vuelve a verificar la proteccion del codigo instalado justo antes de crear la tarea programada y la registra
         con -RequireRestrictedAcl, -AllowedAclPrincipals SIEMPRE activo, -StatusPath, -LogPath, -AlertScriptPath y
         -SqlcmdPath con la ruta verificada.
    Con -WhatIf no modifica nada (ni archivos, ni ACL, ni bandejas, ni tarea, ni Visor de eventos): imprime la
    definicion completa (TASK_PLAN_*) y ejecuta igualmente las verificaciones de solo lectura sobre rutas, solapamiento,
    powershell.exe y sqlcmd.exe.
    Requiere PowerShell como Administrador para el registro real.
.PARAMETER InstallDirectory
    Directorio protegido donde se instala el codigo que ejecuta la tarea (por defecto %ProgramFiles%\GymSystem\Backup).
.PARAMETER RunAsAccount
    Cuenta que ejecuta la tarea (por defecto 'NT AUTHORITY\SYSTEM'). Para una cuenta dedicada sin contrasena guardada
    use una gMSA ('DOMINIO\cuenta$'); este script no acepta ni almacena contrasenas.
.PARAMETER SqlServiceAccount
    Cuenta del servicio SQL Server que escribe el .bak (por defecto 'NT SERVICE\MSSQL$SQLEXPRESS01').
.PARAMETER NoSqlServiceAccount
    No agrega la cuenta del servicio SQL a la lista blanca (p. ej. LocalDB). La lista blanca sigue activa.
.PARAMETER SqlcmdPath
    Ruta explicita a sqlcmd.exe. Si se omite, se busca en PATH y rutas estandar; la ruta encontrada se verifica y se
    fija en la tarea.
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
    [string]$InstallDirectory = "",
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

$SidSystem = "S-1-5-18"
$SidAdmins = "S-1-5-32-544"
$SidTrustedInstaller = "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464"
$TrustedWriterSids = @($SidSystem, $SidAdmins, $SidTrustedInstaller)

$sourceDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$aclScript = Join-Path $sourceDir "Set-BackupDirectoryAcl.ps1"
if ([string]::IsNullOrWhiteSpace($AlertScriptPath)) { $AlertScriptPath = Join-Path $sourceDir "Send-BackupAlert.ps1" }
$AlertScriptPath = [System.IO.Path]::GetFullPath($AlertScriptPath)

$sourceFiles = @(
    (Join-Path $sourceDir "Backup-Database.ps1"),
    (Join-Path $sourceDir "backup-database.sql"),
    $AlertScriptPath
)
foreach ($required in @($sourceFiles + $aclScript)) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
        throw "No se encontro el script requerido '$required'."
    }
}

$configuredAlertOutbox = $null
if (-not [string]::IsNullOrWhiteSpace($AlertConfigPath)) {
    $AlertConfigPath = [System.IO.Path]::GetFullPath($AlertConfigPath)
    if (-not (Test-Path -LiteralPath $AlertConfigPath -PathType Leaf)) { throw "No se encontro -AlertConfigPath '$AlertConfigPath'." }
    try {
        $parsedAlertCfg = Get-Content -LiteralPath $AlertConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $parsedAlertCfg) { throw "el archivo esta vacio" }
        if (-not [string]::IsNullOrWhiteSpace([string]$parsedAlertCfg.OutboxDirectory)) {
            $configuredAlertOutbox = [System.IO.Path]::GetFullPath([string]$parsedAlertCfg.OutboxDirectory).TrimEnd('\')
        }
    } catch {
        throw "El archivo -AlertConfigPath '$AlertConfigPath' no es un JSON valido: $($_.Exception.Message)"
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

$BackupDirectory = [System.IO.Path]::GetFullPath($BackupDirectory).TrimEnd('\')
if ([string]::IsNullOrWhiteSpace($LogDirectory)) { $LogDirectory = Join-Path $BackupDirectory "_estado" }
$LogDirectory = [System.IO.Path]::GetFullPath($LogDirectory).TrimEnd('\')
if ([string]::IsNullOrWhiteSpace($InstallDirectory)) { $InstallDirectory = Join-Path $env:ProgramFiles "GymSystem\Backup" }
$InstallDirectory = [System.IO.Path]::GetFullPath($InstallDirectory).TrimEnd('\')
$logPath = Join-Path $LogDirectory "gym-backup.log"
$statusPath = Join-Path $LogDirectory "gym-backup-status.json"
$powershellExe = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"

$programData = if ([string]::IsNullOrWhiteSpace($env:ProgramData)) { "C:\ProgramData" } else { $env:ProgramData }
$defaultAlertParent = [System.IO.Path]::GetFullPath((Join-Path $programData "GymSystem")).TrimEnd('\')
$defaultAlertOutbox = [System.IO.Path]::GetFullPath((Join-Path $defaultAlertParent "BackupAlerts")).TrimEnd('\')
$outboxesToProtect = New-Object System.Collections.Generic.List[string]
$outboxesToProtect.Add($defaultAlertOutbox)
if (-not [string]::IsNullOrWhiteSpace($configuredAlertOutbox) -and -not $outboxesToProtect.Contains($configuredAlertOutbox)) {
    $outboxesToProtect.Add($configuredAlertOutbox)
}

$runAsIsBuiltin = $RunAsAccount -match '^(NT AUTHORITY\\SYSTEM|SYSTEM|S-1-5-18)$'
$serviceAccounts = @()
if (-not $NoSqlServiceAccount -and -not [string]::IsNullOrWhiteSpace($SqlServiceAccount)) { $serviceAccounts += $SqlServiceAccount }
if (-not $runAsIsBuiltin) { $serviceAccounts += $RunAsAccount }
# Lista blanca SIEMPRE activa: sin cuentas de servicio queda en SYSTEM (+ Administradores, implicitos en Backup-Database.ps1)
$allowedArg = if ($serviceAccounts.Count -gt 0) { ($serviceAccounts -join ';') } else { $SidSystem }

# ---------------- Validacion de solapamiento de rutas ----------------
function Test-PathOverlap {
    param([string]$PathA, [string]$PathB)
    $normA = [System.IO.Path]::GetFullPath($PathA).TrimEnd('\', '/')
    $normB = [System.IO.Path]::GetFullPath($PathB).TrimEnd('\', '/')
    if ($normA.Equals($normB, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($normA.StartsWith(($normB + '\'), [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($normB.StartsWith(($normA + '\'), [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    return $false
}

if (Test-PathOverlap -PathA $InstallDirectory -PathB $BackupDirectory) {
    throw "RUTA_SOLAPADA: -InstallDirectory ('$InstallDirectory') y -BackupDirectory ('$BackupDirectory') no pueden coincidir ni estar una dentro de la otra."
}
if (Test-PathOverlap -PathA $InstallDirectory -PathB $LogDirectory) {
    throw "RUTA_SOLAPADA: -InstallDirectory ('$InstallDirectory') y -LogDirectory ('$LogDirectory') no pueden coincidir ni estar una dentro de la otra."
}
foreach ($ob in $outboxesToProtect) {
    if (Test-PathOverlap -PathA $InstallDirectory -PathB $ob) {
        throw "RUTA_SOLAPADA: -InstallDirectory ('$InstallDirectory') y la bandeja de alertas ('$ob') no pueden coincidir ni estar una dentro de la otra."
    }
}

# ---------------- Verificacion de rutas protegidas ----------------
$WriteMask = 0x2 -bor 0x4 -bor 0x10 -bor 0x40 -bor 0x100 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x10000000 -bor 0x40000000
$ReplaceMask = 0x40 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x10000000
$CreateFileMask = 0x2 -bor 0x10000000 -bor 0x40000000

function Get-UntrustedAccess {
    param(
        [string]$Path,
        [int]$Mask,
        [string[]]$AllowedWriters = $TrustedWriterSids
    )
    $found = @()
    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    $ownerSid = $null
    try {
        $ownerSid = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    } catch {
        try { $ownerSid = (New-Object System.Security.Principal.NTAccount($acl.Owner)).Translate([System.Security.Principal.SecurityIdentifier]).Value } catch { $ownerSid = $null }
    }
    if ($null -eq $ownerSid -or ($TrustedWriterSids -notcontains $ownerSid)) { $found += "propietario no confiable $($acl.Owner)" }
    foreach ($rule in $acl.Access) {
        if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }
        if (($rule.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0) { continue }
        if (([int]$rule.FileSystemRights -band $Mask) -eq 0) { continue }
        $sid = $null
        try {
            $sid = $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
        } catch {
            $found += "$($rule.IdentityReference.Value) [SID no resoluble]"
            continue
        }
        if ($AllowedWriters -notcontains $sid) { $found += "$($rule.IdentityReference.Value) [$($rule.FileSystemRights)]" }
    }
    return $found
}

function Assert-ProtectedPath {
    param([string]$Label, [string]$Path)
    $problems = @()
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    foreach ($p in (Get-UntrustedAccess -Path $item.FullName -Mask $WriteMask)) { $problems += "$($item.FullName): $p" }
    $parent = if ($item.PSIsContainer) { $item.Parent } else { $item.Directory }
    if (-not $item.PSIsContainer -and $null -ne $parent) {
        foreach ($p in (Get-UntrustedAccess -Path $parent.FullName -Mask $WriteMask)) { $problems += "$($parent.FullName): $p" }
        $parent = $parent.Parent
    }
    while ($null -ne $parent) {
        foreach ($p in (Get-UntrustedAccess -Path $parent.FullName -Mask $ReplaceMask)) {
            $problems += "$($parent.FullName): $p"
        }
        $parent = $parent.Parent
    }
    if ($problems.Count -gt 0) {
        throw "RUTA_NO_PROTEGIDA ($Label): modificable o propiedad de cuentas no administradoras -> $($problems -join '; ')"
    }
    Write-Host "PATH_PROTECTED=OK ($Label) $($item.FullName)" -ForegroundColor Green
}

function Assert-ProtectedAncestors {
    param([string]$Label, [string]$TargetPath)
    $ancestor = [System.IO.Directory]::GetParent([System.IO.Path]::GetFullPath($TargetPath).TrimEnd('\'))
    $ancestorProblems = @()
    while ($null -ne $ancestor) {
        if ($ancestor.Exists) {
            foreach ($p in (Get-UntrustedAccess -Path $ancestor.FullName -Mask $ReplaceMask)) {
                $ancestorProblems += "$($ancestor.FullName): $p"
            }
        }
        $ancestor = $ancestor.Parent
    }
    if ($ancestorProblems.Count -gt 0) {
        throw "RUTA_NO_PROTEGIDA ($Label): sus carpetas superiores permiten reemplazar el contenido o tienen propietario no confiable -> $($ancestorProblems -join '; ')"
    }
}

function Assert-ProtectedAlertOutbox {
    param([string]$Path, [string]$TaskSid)
    $problems = @()
    $allowedOutboxWriters = @($TrustedWriterSids)
    if ($TrustedWriterSids -notcontains $TaskSid) { $allowedOutboxWriters += $TaskSid }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    foreach ($p in (Get-UntrustedAccess -Path $item.FullName -Mask $WriteMask -AllowedWriters $allowedOutboxWriters)) {
        $problems += "$($item.FullName): $p"
    }
    $parent = $item.Parent
    while ($null -ne $parent) {
        foreach ($p in (Get-UntrustedAccess -Path $parent.FullName -Mask $ReplaceMask -AllowedWriters $TrustedWriterSids)) {
            $problems += "$($parent.FullName): $p"
        }
        $parent = $parent.Parent
    }
    $acl = Get-Acl -LiteralPath $item.FullName -ErrorAction Stop
    $hasWrite = $false
    $writeDenied = $false
    foreach ($rule in $acl.Access) {
        if (($rule.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0) { continue }
        if (([int]$rule.FileSystemRights -band $CreateFileMask) -eq 0) { continue }
        try { $ruleSid = $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } catch { continue }
        if ($ruleSid -eq $TaskSid) {
            if ($rule.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Deny) { $writeDenied = $true }
            if ($rule.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Allow) { $hasWrite = $true }
        }
    }
    if ($writeDenied -or -not $hasWrite) {
        $problems += "$($item.FullName): la cuenta de la tarea ($TaskSid) no tiene permiso de escritura"
    }
    if ($problems.Count -gt 0) {
        throw "RUTA_NO_PROTEGIDA (bandeja de alertas): $($problems -join '; ')"
    }
}

function Find-SqlcmdForTask {
    $cmd = Get-Command sqlcmd.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($c in @(
        "${env:ProgramFiles}\Microsoft SQL Server\Client SDK\ODBC\180\Tools\Binn\sqlcmd.exe",
        "${env:ProgramFiles}\Microsoft SQL Server\Client SDK\ODBC\170\Tools\Binn\sqlcmd.exe",
        "${env:ProgramFiles}\Microsoft SQL Server\Client SDK\ODBC\130\Tools\Binn\sqlcmd.exe",
        "${env:ProgramFiles(x86)}\Microsoft SQL Server\Client SDK\ODBC\130\Tools\Binn\sqlcmd.exe",
        "${env:ProgramFiles}\Microsoft SQL Server\110\Tools\Binn\sqlcmd.exe")) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    return $null
}

if ([string]::IsNullOrWhiteSpace($SqlcmdPath)) {
    $SqlcmdPath = Find-SqlcmdForTask
} else {
    $SqlcmdPath = [System.IO.Path]::GetFullPath($SqlcmdPath)
    if (-not (Test-Path -LiteralPath $SqlcmdPath -PathType Leaf)) { throw "No se encontro -SqlcmdPath '$SqlcmdPath'." }
}

Assert-ProtectedPath -Label "powershell.exe" -Path $powershellExe
if ($SqlcmdPath) {
    Assert-ProtectedPath -Label "sqlcmd.exe" -Path $SqlcmdPath
} elseif ($WhatIfPreference) {
    Write-Warning "No se encontro sqlcmd.exe; el registro real fallara hasta instalarlo."
} else {
    throw "No se encontro sqlcmd.exe; instale las herramientas de linea de comandos de SQL Server o indique -SqlcmdPath."
}

# Las carpetas superiores del directorio de instalacion y de las bandejas deben ser confiables (ACL y propietario)
Assert-ProtectedAncestors -Label "directorio de instalacion" -TargetPath $InstallDirectory
foreach ($ob in $outboxesToProtect) {
    Assert-ProtectedAncestors -Label "bandeja de alertas" -TargetPath $ob
}

$installedBackup = Join-Path $InstallDirectory "Backup-Database.ps1"
$installedAlert = Join-Path $InstallDirectory ([System.IO.Path]::GetFileName($AlertScriptPath))
$installedConfig = if ([string]::IsNullOrWhiteSpace($AlertConfigPath)) { "" } else { Join-Path $InstallDirectory "backup-alert.json" }

function Format-TaskArg {
    param([string]$Value)
    return '"' + $Value + '"'
}

$argParts = @(
    "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
    "-File", (Format-TaskArg $installedBackup),
    "-ServerInstance", (Format-TaskArg $ServerInstance),
    "-BackupDirectory", (Format-TaskArg $BackupDirectory),
    "-RetentionDays", "$RetentionDays",
    "-RequireRestrictedAcl",
    "-AllowedAclPrincipals", (Format-TaskArg $allowedArg),
    "-LogPath", (Format-TaskArg $logPath),
    "-StatusPath", (Format-TaskArg $statusPath),
    "-AlertScriptPath", (Format-TaskArg $installedAlert)
)
if ($installedConfig) { $argParts += @("-AlertConfigPath", (Format-TaskArg $installedConfig)) }
if ($SqlcmdPath) { $argParts += @("-SqlcmdPath", (Format-TaskArg $SqlcmdPath)) }
$taskArguments = $argParts -join " "

Write-Host "====================================================" -ForegroundColor Cyan
Write-Host " Gym System - Registro de tarea programada de respaldo" -ForegroundColor Cyan
Write-Host "====================================================" -ForegroundColor Cyan
Write-Host "TASK_PLAN_NAME=$TaskPath$TaskName"
Write-Host "TASK_PLAN_TRIGGER=Daily $DailyAt"
Write-Host "TASK_PLAN_RUNAS=$RunAsAccount"
Write-Host "TASK_PLAN_INSTALL=$InstallDirectory"
Write-Host "TASK_PLAN_EXECUTE=$powershellExe"
Write-Host "TASK_PLAN_ARGUMENTS=$taskArguments"
Write-Host "TASK_PLAN_TIMELIMIT_MIN=$ExecutionTimeLimitMinutes"
Write-Host "TASK_PLAN_EVENTLOG=Application/GymSystemBackup (1000 OK, 1001 FALLO)"
Write-Host "TASK_PLAN_ACL=$(if ($SkipAcl) { 'omitida (-SkipAcl)' } else { 'SYSTEM; Administradores; ' + $allowedArg })"
Write-Host "TASK_PLAN_ALERT_OUTBOX=$($outboxesToProtect -join '; ')"

$action = New-ScheduledTaskAction -Execute $powershellExe -Argument $taskArguments -WorkingDirectory $InstallDirectory
$trigger = New-ScheduledTaskTrigger -Daily -At $atTime
if ($runAsIsBuiltin) {
    $principal = New-ScheduledTaskPrincipal -UserId "NT AUTHORITY\SYSTEM" -LogonType ServiceAccount -RunLevel Highest
} elseif ($RunAsAccount.EndsWith('$')) {
    $principal = New-ScheduledTaskPrincipal -UserId $RunAsAccount -LogonType Password -RunLevel Highest
} else {
    $principal = New-ScheduledTaskPrincipal -UserId $RunAsAccount -LogonType S4U -RunLevel Highest
}
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes $ExecutionTimeLimitMinutes) -MultipleInstances IgnoreNew

$icacls = Join-Path $env:SystemRoot "System32\icacls.exe"
$adminsSid = New-Object System.Security.Principal.SecurityIdentifier($SidAdmins)
$inherit = [System.Security.AccessControl.InheritanceFlags]"ContainerInherit, ObjectInherit"
$noInherit = [System.Security.AccessControl.InheritanceFlags]::None
$prop = [System.Security.AccessControl.PropagationFlags]::None
$allow = [System.Security.AccessControl.AccessControlType]::Allow

$installedCopies = @()

# ---------------- Instalacion protegida del codigo ----------------
if ($PSCmdlet.ShouldProcess($InstallDirectory, "Instalar codigo de respaldo en directorio protegido (SYSTEM/Administradores)")) {
    if (-not (Test-Path -LiteralPath $InstallDirectory -PathType Container)) {
        New-Item -ItemType Directory -Path $InstallDirectory -Force | Out-Null
    }
    $ownInstOut = & $icacls $InstallDirectory "/setowner" "*$SidAdmins" "/C" "/Q" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "icacls /setowner fallo en '$InstallDirectory': $($ownInstOut -join ' ')" }

    $sec = New-Object System.Security.AccessControl.DirectorySecurity
    $sec.SetAccessRuleProtection($true, $false)
    $sec.SetOwner($adminsSid)
    foreach ($sid in @($SidSystem, $SidAdmins)) {
        $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
            (New-Object System.Security.Principal.SecurityIdentifier($sid)),
            [System.Security.AccessControl.FileSystemRights]::FullControl, $inherit, $prop, $allow)))
    }
    if (-not $runAsIsBuiltin) {
        $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
            (New-Object System.Security.Principal.NTAccount($RunAsAccount)),
            [System.Security.AccessControl.FileSystemRights]::ReadAndExecute, $inherit, $prop, $allow)))
    }
    [System.IO.Directory]::SetAccessControl($InstallDirectory, $sec)

    $copies = @($sourceFiles | ForEach-Object { @{ From = $_; To = (Join-Path $InstallDirectory ([System.IO.Path]::GetFileName($_))) } })
    if ($installedConfig) { $copies += @{ From = $AlertConfigPath; To = $installedConfig } }
    foreach ($c in $copies) {
        if (-not [System.IO.Path]::GetFullPath($c.From).Equals([System.IO.Path]::GetFullPath($c.To), [System.StringComparison]::OrdinalIgnoreCase)) {
            Copy-Item -LiteralPath $c.From -Destination $c.To -Force
        }
        $ownFileOut = & $icacls $c.To "/setowner" "*$SidAdmins" "/C" "/Q" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "icacls /setowner fallo en '$($c.To)': $($ownFileOut -join ' ')" }
        $fileSec = New-Object System.Security.AccessControl.FileSecurity
        $fileSec.SetOwner($adminsSid)
        $fileSec.SetAccessRuleProtection($false, $false)
        [System.IO.File]::SetAccessControl($c.To, $fileSec)
        $icaclsOut = & $icacls $c.To "/reset" "/C" "/Q" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "icacls /reset fallo en '$($c.To)': $($icaclsOut -join ' ')" }
    }
    $installedCopies = $copies
    foreach ($c in $installedCopies) {
        Assert-ProtectedPath -Label ([System.IO.Path]::GetFileName($c.To)) -Path $c.To
    }
    Assert-ProtectedPath -Label "directorio de instalacion" -Path $InstallDirectory
    Write-Host "TASK_INSTALLED=$InstallDirectory ($($installedCopies.Count) archivos)" -ForegroundColor Green
}

$applied = $false
if ($PSCmdlet.ShouldProcess("Application/GymSystemBackup", "Registrar origen de eventos")) {
    if (-not [System.Diagnostics.EventLog]::SourceExists("GymSystemBackup")) {
        [System.Diagnostics.EventLog]::CreateEventSource("GymSystemBackup", "Application")
    }
}

if (-not $SkipAcl) {
    if ($PSCmdlet.ShouldProcess($BackupDirectory, "Crear directorio y aplicar ACL restringida (propietario, carpeta, archivos y subcarpetas)")) {
        $aclAccounts = @($serviceAccounts)
        $null = & $aclScript -Path $BackupDirectory -ServiceAccount $aclAccounts -CreateIfMissing
    }
}

if ($PSCmdlet.ShouldProcess($LogDirectory, "Crear directorio de bitacora y estado")) {
    if (-not (Test-Path -LiteralPath $LogDirectory)) {
        New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
    }
}

# ---------------- Proteccion de bandejas de alertas (reserva + configurada) ----------------
foreach ($ob in $outboxesToProtect) {
    if ($PSCmdlet.ShouldProcess($ob, "Crear y proteger bandeja de alertas (SYSTEM/Administradores + escritura para cuenta de tarea)")) {
        $runAsSid = if ($runAsIsBuiltin) {
            $SidSystem
        } else {
            (New-Object System.Security.Principal.NTAccount($RunAsAccount)).Translate([System.Security.Principal.SecurityIdentifier]).Value
        }

        if ($ob.Equals($defaultAlertOutbox, [System.StringComparison]::OrdinalIgnoreCase)) {
            if (-not (Test-Path -LiteralPath $defaultAlertParent -PathType Container)) {
                New-Item -ItemType Directory -Path $defaultAlertParent -Force | Out-Null
            }
            $ownParentOut = & $icacls $defaultAlertParent "/setowner" "*$SidAdmins" "/C" "/Q" 2>&1
            if ($LASTEXITCODE -ne 0) { throw "icacls /setowner fallo en '$defaultAlertParent': $($ownParentOut -join ' ')" }
            $pSec = New-Object System.Security.AccessControl.DirectorySecurity
            $pSec.SetOwner($adminsSid)
            $pSec.SetAccessRuleProtection($true, $false)
            foreach ($sid in @($SidSystem, $SidAdmins)) {
                $pSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                    (New-Object System.Security.Principal.SecurityIdentifier($sid)),
                    [System.Security.AccessControl.FileSystemRights]::FullControl, $inherit, $prop, $allow)))
            }
            if (-not $runAsIsBuiltin) {
                $pSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                    (New-Object System.Security.Principal.SecurityIdentifier($runAsSid)),
                    [System.Security.AccessControl.FileSystemRights]::ReadAndExecute, $noInherit, $prop, $allow)))
            }
            [System.IO.Directory]::SetAccessControl($defaultAlertParent, $pSec)
        }

        if (-not (Test-Path -LiteralPath $ob -PathType Container)) {
            New-Item -ItemType Directory -Path $ob -Force | Out-Null
        }
        $ownObOut = & $icacls $ob "/setowner" "*$SidAdmins" "/T" "/C" "/Q" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "icacls /setowner fallo en '$ob': $($ownObOut -join ' ')" }

        $obSec = New-Object System.Security.AccessControl.DirectorySecurity
        $obSec.SetOwner($adminsSid)
        $obSec.SetAccessRuleProtection($true, $false)
        foreach ($sid in @($SidSystem, $SidAdmins)) {
            $obSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                (New-Object System.Security.Principal.SecurityIdentifier($sid)),
                [System.Security.AccessControl.FileSystemRights]::FullControl, $inherit, $prop, $allow)))
        }
        if (-not $runAsIsBuiltin) {
            $obSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                (New-Object System.Security.Principal.SecurityIdentifier($runAsSid)),
                [System.Security.AccessControl.FileSystemRights]::Modify, $inherit, $prop, $allow)))
        }
        [System.IO.Directory]::SetAccessControl($ob, $obSec)

        foreach ($child in @(Get-ChildItem -LiteralPath $ob -Force -ErrorAction Stop)) {
            $resetArgs = @($child.FullName, "/reset", "/C", "/Q")
            if ($child.PSIsContainer) { $resetArgs += "/T" }
            $resetOut = & $icacls @resetArgs 2>&1
            if ($LASTEXITCODE -ne 0) { throw "icacls /reset fallo en '$($child.FullName)': $($resetOut -join ' ')" }
        }

        Assert-ProtectedAlertOutbox -Path $ob -TaskSid $runAsSid
        Write-Host "TASK_ALERT_OUTBOX_PROTECTED=$ob" -ForegroundColor Green
    }
}

if ($PSCmdlet.ShouldProcess("$TaskPath$TaskName", "Registrar tarea programada diaria $DailyAt")) {
    # Re-verificacion final de la proteccion del codigo instalado justo antes de crear la tarea
    Assert-ProtectedPath -Label "directorio de instalacion (verificacion final)" -Path $InstallDirectory
    foreach ($c in $installedCopies) {
        Assert-ProtectedPath -Label ("$([System.IO.Path]::GetFileName($c.To)) (verificacion final)") -Path $c.To
    }
    Assert-ProtectedPath -Label "powershell.exe (verificacion final)" -Path $powershellExe
    if ($SqlcmdPath) {
        Assert-ProtectedPath -Label "sqlcmd.exe (verificacion final)" -Path $SqlcmdPath
    }

    $task = Register-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description "Respaldo verificado diario de SistemaGimnasio con alerta al responsable ante fallo (Docs/OPERATIONS.md)." -Force
    $applied = $true
    Write-Host "TASK_REGISTERED=$($task.TaskPath)$($task.TaskName)" -ForegroundColor Green
} else {
    Write-Host "TASK_WHATIF=NO_CHANGES (no se instalo codigo ni se registro la tarea, ni se modifico ACL, directorio o Visor de eventos)" -ForegroundColor Gray
}

return [PSCustomObject]@{
    TaskName         = $TaskName
    TaskPath         = $TaskPath
    InstallDirectory = $InstallDirectory
    Arguments        = $taskArguments
    StatusPath       = $statusPath
    LogPath          = $logPath
    Registered       = $applied
    AllowedAcl       = $allowedArg
    AlertOutboxes    = @($outboxesToProtect)
}
