<#
.SYNOPSIS
    Simulacro medido de respaldo y restauracion en OTRA instancia con datos sinteticos (RTO/RPO), tarea programada con
    alerta ante fallo y acceso restringido al destino (Issue #7).
.DESCRIPTION
    Fase A (sin SQL, siempre):
      A1. Register-BackupTask.ps1 -WhatIf imprime la definicion completa de la tarea y no modifica nada.
      A2. Register-BackupTask.ps1 rechaza parametros invalidos.
      A3. Set-BackupDirectoryAcl.ps1 detecta ACL amplia (-VerifyOnly), respeta -WhatIf y aplica la lista blanca
          (SYSTEM, Administradores y cuenta de servicio) sin herencia.
      A4. Backup-Database.ps1 -RequireRestrictedAcl -AllowedAclPrincipals falla cerrado con un principal fuera de la lista.
      A5. Un fallo de respaldo (sqlcmd ausente) produce alerta: codigo != 0, archivo de estado FAILED, alerta en bandeja,
          bitacora ERROR, evento 1001 en el Visor de eventos y copia previa conservada.
      A6. Send-BackupAlert.ps1 con SMTP configurado (sin secretos) registra el fallo de envio y sale con codigo 2.
      Antes de crear nada (deuda #70): si el equipo ya tiene respaldo configurado (bandeja o JSON en %ProgramData%\GymSystem,
          codigo en %ProgramFiles%\GymSystem\Backup, tarea programada de respaldo o GYM_BACKUP_ALERT_CONFIG) o si no se puede
          comprobar (p. ej. sin elevacion), aborta con DRILL_ABORTED y codigo 3. Al terminar repite la misma comprobacion:
          el simulacro no debe haber creado ninguno de esos elementos.
      A7. Deuda #41/#70: una junction no elude RUTA_SOLAPADA; un JSON de alertas de origen modificable por no administradores
          (directo, por junction o con permiso de reemplazo en un ancestro de la ruta fisica) se rechaza antes de leerlo;
          un JSON valido en UTF-16LE (con BOM de Out-File y sin BOM, ambos instalados y reescritos a UTF-8 con BOM) es leido
          desde la copia instalada por Send-BackupAlert; la bandeja no puede coincidir con el destino (ni por alias 8.3
          inexistente como GYMBAC~1 ni en la comprobacion post-creacion previa a ACL via recurso compartido temporal loopback
          UNC sin depender de C$); la tarea S4U sin '$' recibe -TaskAccount y su bandeja se acepta; un OutboxDirectory o
          -TaskAccount invalido no suprime la alerta de reserva; una bandeja de reserva explicita nunca cae a la del equipo y
          ningun subproceso hereda GYM_BACKUP_ALERT_CONFIG (configuracion canario activa durante todo el simulacro).
    Fase B (en vivo; obligatoria con -RequireLive, sin SKIP):
      B1. Crea dos instancias LocalDB privadas (origen y destino) y carga el esquema database/SistemaGimnasio.sql con
          datos sinteticos.
      B2. Respaldo real con Backup-Database.ps1 (sqlcmd -b, CHECKSUM, VERIFYONLY, ACL en lista blanca, retencion).
      B3. Escrituras posteriores al respaldo (perdida simulada) e incidente declarado.
      B4. Restauracion en la instancia destino con scripts/restore-drill.sql, comparacion de conteos y checksums de
          todas las tablas, medicion de RTO y RPO frente a objetivos configurables.
      B5. Fallo SQL real (base inexistente) con sqlcmd -b: codigo != 0, alerta y copias previas conservadas.
      B6. Tarea programada real (requiere Administrador): registro con -AlertFallbackOutboxDirectory aislado, ejecucion
          forzada como SYSTEM con fallo en bandeja configurada y con caida forzada a la bandeja de reserva aislada
          (comprobando que SYSTEM no crea %ProgramData%\GymSystem en el equipo); despues se elimina.
    Resultado: resumen JSON y Markdown en -ResultDirectory y en $env:GITHUB_STEP_SUMMARY.
    Solo usa datos sinteticos; nunca datos reales de socios ni plantillas biometricas.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot,
    [switch]$RequireLive,
    [double]$RtoTargetMinutes = 30,
    [double]$RpoTargetHours = 24,
    [string]$ResultDirectory = "",
    [int]$SyntheticMembers = 250,
    [int]$SyntheticPayments = 600,
    [int]$SyntheticVisits = 400,
    [int]$SyntheticSales = 120,
    [int]$SyntheticCancelledSales = 6,
    [int]$LostPayments = 7,
    [int]$LostVisits = 5,
    [int]$LostSales = 4
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = if ($PSScriptRoot) { Split-Path -Parent $PSScriptRoot } else { (Get-Location).Path }
}
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).ProviderPath

$script:totalChecks = 0
$script:passedChecks = 0
$script:failedChecks = 0
$script:bodyChecks = 0
$script:checkLog = New-Object System.Collections.Generic.List[object]

function Assert-Check {
    param([string]$Name, [bool]$Success, [string]$Message)
    $script:totalChecks++
    if ($Success) {
        $script:passedChecks++
        Write-Host "[PASS] $($Name): $Message" -ForegroundColor Green
    } else {
        $script:failedChecks++
        Write-Host "[FAIL] $($Name): $Message" -ForegroundColor Red
    }
    $script:checkLog.Add([PSCustomObject]@{ Name = $Name; Passed = $Success; Message = $Message })
}

function Invoke-PsFile {
    # Todo subproceso del simulacro corre con %ProgramData% aislado y sin GYM_BACKUP_ALERT_CONFIG: ni la bandeja ni la
    # configuracion (con posible SMTP) del equipo son alcanzables. Estas variables NO llegan a la tarea SYSTEM: esa se
    # aisla con -AlertFallbackOutboxDirectory (ver Invoke-DrillRegistration).
    param(
        [string]$ScriptPath,
        [object[]]$Arguments = @(),
        [string]$ProgramDataOverride = "",
        [switch]$InheritAlertConfigEnv
    )
    $effectiveProgramData = if (-not [string]::IsNullOrWhiteSpace($ProgramDataOverride)) { $ProgramDataOverride } else { $script:drillProgramData }
    if ([string]::IsNullOrWhiteSpace($effectiveProgramData)) { throw "Aislamiento no inicializado: no se ejecuta '$ScriptPath' con el ProgramData real." }
    $prev = $ErrorActionPreference
    $prevProgramData = $env:ProgramData
    $prevAlertEnv = $env:GYM_BACKUP_ALERT_CONFIG
    $ErrorActionPreference = "Continue"
    try {
        $env:ProgramData = $effectiveProgramData
        if (-not $InheritAlertConfigEnv) { $env:GYM_BACKUP_ALERT_CONFIG = $null }
        $raw = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $ScriptPath @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        $env:ProgramData = $prevProgramData
        $env:GYM_BACKUP_ALERT_CONFIG = $prevAlertEnv
        $ErrorActionPreference = $prev
    }
    $lines = @($raw | ForEach-Object { if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ } })
    return [PSCustomObject]@{ ExitCode = $code; Lines = $lines; Text = ($lines -join "`n") }
}

function Get-HostBackupDirectories {
    # Rutas reales del equipo que usa un respaldo configurado. Se consulta la carpeta conocida ademas de la variable de
    # entorno: SYSTEM usa la primera aunque este proceso tenga la variable redirigida.
    $dirs = New-Object System.Collections.Generic.List[string]
    foreach ($root in @([Environment]::GetFolderPath('CommonApplicationData'), $env:ProgramData)) {
        if (-not [string]::IsNullOrWhiteSpace($root)) { $dirs.Add([System.IO.Path]::GetFullPath((Join-Path $root "GymSystem"))) }
    }
    # En PowerShell de 32 bits las dos primeras son "Program Files (x86)"; ProgramW6432 es siempre la de 64 bits.
    foreach ($root in @([Environment]::GetFolderPath('ProgramFiles'), $env:ProgramFiles, $env:ProgramW6432)) {
        if (-not [string]::IsNullOrWhiteSpace($root)) { $dirs.Add([System.IO.Path]::GetFullPath((Join-Path $root "GymSystem\Backup"))) }
    }
    return @($dirs | Select-Object -Unique)
}

function Test-DrillEventSubscription {
    # $true si una tarea con este desencadenador por evento podria arrancar con los eventos sinteticos 1000/1001 de origen
    # GymSystemBackup: los cita, o escucha el registro Application sin filtrar por origen. Ante la duda, $true.
    param([string]$Subscription)
    if ($Subscription -match 'GymSystemBackup') { return $true }
    try { $xml = [xml]$Subscription } catch { return $Subscription -match 'Application' }
    foreach ($select in @($xml.SelectNodes('//Select'))) {
        $channel = $select.GetAttribute('Path')
        if ([string]::IsNullOrWhiteSpace($channel)) { $channel = $select.ParentNode.GetAttribute('Path') }
        if ($channel -eq 'Application' -and $select.InnerText -notmatch 'Provider') { return $true }
    }
    return $false
}

function Get-HostBackupMarkers {
    # Indicios de respaldo configurado en el equipo (solo lectura). Cualquier error se propaga: el llamador falla cerrado.
    $markers = New-Object System.Collections.Generic.List[string]
    foreach ($dir in (Get-HostBackupDirectories)) {
        if (Test-Path -LiteralPath $dir -ErrorAction Stop) { $markers.Add("carpeta '$dir'") }
    }
    foreach ($scope in @('Process', 'User', 'Machine')) {
        if (-not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable('GYM_BACKUP_ALERT_CONFIG', $scope))) {
            $markers.Add("variable GYM_BACKUP_ALERT_CONFIG ($scope)")
        }
    }
    foreach ($t in @(Get-ScheduledTask -ErrorAction Stop)) {
        $commandText = (@($t.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join ' ')
        if ($t.TaskPath -like '\GymSystem\*' -or $commandText -match 'Backup-Database\.ps1|Send-BackupAlert\.ps1') {
            $markers.Add("tarea programada '$($t.TaskPath)$($t.TaskName)'")
        } elseif ($t.TaskPath -notlike '\Microsoft\*' -and
            @($t.Triggers | Where-Object { $_.Subscription -and (Test-DrillEventSubscription -Subscription $_.Subscription) }).Count -gt 0) {
            $markers.Add("tarea programada '$($t.TaskPath)$($t.TaskName)' (se dispara con los eventos GymSystemBackup que emite el simulacro)")
        }
    }
    return @($markers)
}

function Test-DrillPathOverlap {
    param([string]$PathA, [string]$PathB)
    $a = [System.IO.Path]::GetFullPath($PathA).TrimEnd('\') + '\'
    $b = [System.IO.Path]::GetFullPath($PathB).TrimEnd('\') + '\'
    return $a.StartsWith($b, [System.StringComparison]::OrdinalIgnoreCase) -or $b.StartsWith($a, [System.StringComparison]::OrdinalIgnoreCase)
}

function Stop-DrillBeforeChanges {
    param([string]$Reason, [string]$Detail)
    Write-Host "DRILL_ABORTED=$Reason" -ForegroundColor Red
    Write-Host "El simulacro no se ejecuto y no se modifico nada en el equipo. $Detail" -ForegroundColor Red
    exit 3
}

function Invoke-DrillRegistration {
    # Unica via para registrar tareas reales: nombre con el identificador de la corrida (la limpieza las localiza por el,
    # aunque un intento previo fallara) y bandeja de reserva aislada fijada en la propia tarea, porque SYSTEM no hereda
    # el %ProgramData% redirigido de este proceso.
    param(
        [Parameter(Mandatory = $true)][string]$TaskName,
        [Parameter(Mandatory = $true)][object[]]$Arguments,
        [string]$FallbackOutbox = "",
        [string]$ProgramDataOverride = "",
        [string]$TaskPath = $drillTaskPath,
        # Sin bandeja aislada en la tarea: solo para probar la bandeja por defecto (en un %ProgramData% redirigido) con un
        # nombre que Windows no puede guardar, de modo que nunca exista una tarea SYSTEM que use la bandeja real.
        [switch]$UseDefaultFallback
    )
    if (-not $TaskName.Contains($runId)) { throw "El nombre de tarea '$TaskName' debe contener el identificador de la corrida '$runId'." }
    $all = @($Arguments) + @("-TaskName", $TaskName, "-TaskPath", $TaskPath)
    if ($UseDefaultFallback) {
        if ($TaskName -notmatch '[<>?]' -or [string]::IsNullOrWhiteSpace($ProgramDataOverride) -or $FallbackOutbox) {
            throw "-UseDefaultFallback exige un nombre de tarea que Windows no admita, -ProgramDataOverride y ningun -FallbackOutbox."
        }
    } else {
        if ([string]::IsNullOrWhiteSpace($FallbackOutbox)) { $FallbackOutbox = $defaultOutbox }
        $all += @("-AlertFallbackOutboxDirectory", $FallbackOutbox)
    }
    return Invoke-PsFile -ScriptPath $registerPs1 -Arguments $all -ProgramDataOverride $ProgramDataOverride
}

function Get-DrillTasks {
    param([string]$NamePattern = "*")
    return @(Get-ScheduledTask -TaskPath $drillTaskPath -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like "*$runId*" -and $_.TaskName -like $NamePattern })
}

function Remove-DrillTasks {
    # Intenta eliminar todas aunque alguna falle y despues informa de todos los fallos
    param([string]$NamePattern = "*")
    $errors = @()
    foreach ($t in @(Get-DrillTasks -NamePattern $NamePattern)) {
        try {
            if ($t.State -eq 'Running') { Stop-ScheduledTask -InputObject $t -ErrorAction SilentlyContinue }
            Unregister-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Confirm:$false -ErrorAction Stop
        } catch {
            $errors += "$($t.TaskName): $($_.Exception.Message)"
        }
    }
    if ($errors.Count -gt 0) { throw "No se pudieron eliminar tareas del simulacro: $($errors -join '; ')" }
}

function Invoke-DrillTask {
    # Ejecuta la tarea y espera a que termine ESTA corrida (LastRunTime distinto del anterior).
    param([string]$TaskName, [int]$TimeoutSeconds = 150)
    $before = (Get-ScheduledTaskInfo -TaskName $TaskName -TaskPath $drillTaskPath).LastRunTime
    Start-ScheduledTask -TaskName $TaskName -TaskPath $drillTaskPath
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        Start-Sleep -Seconds 3
        $state = [string](Get-ScheduledTask -TaskName $TaskName -TaskPath $drillTaskPath).State
        $info = Get-ScheduledTaskInfo -TaskName $TaskName -TaskPath $drillTaskPath
    } while ((Get-Date) -lt $deadline -and ($state -eq 'Running' -or $state -eq 'Queued' -or $info.LastRunTime -eq $before))
    return [PSCustomObject]@{ LastTaskResult = $info.LastTaskResult; State = $state; Finished = ($state -eq 'Ready' -and $info.LastRunTime -ne $before) }
}

function Invoke-Native {
    param([string]$Exe, [object[]]$Arguments = @())
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $raw = & $Exe @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    $lines = @($raw | ForEach-Object { if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ } })
    return [PSCustomObject]@{ ExitCode = $code; Lines = $lines; Text = ($lines -join "`n") }
}

function Get-FailureEvents {
    param([datetime]$Since)
    $found = @()
    try {
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; StartTime = $Since } -ErrorAction Stop)
        $found = @($events | Where-Object {
            ($_.ProviderName -eq 'GymSystemBackup' -and $_.Id -eq 1001) -or
            ($_.ProviderName -eq 'WSH' -and $_.Message -match 'GymSystemBackup EventId=1001')
        })
    } catch {
        $found = @()
    }
    return $found
}

function Find-Sqlcmd {
    $cmd = Get-Command sqlcmd.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        "${env:ProgramFiles}\Microsoft SQL Server\Client SDK\ODBC\180\Tools\Binn\sqlcmd.exe",
        "${env:ProgramFiles}\Microsoft SQL Server\Client SDK\ODBC\170\Tools\Binn\sqlcmd.exe",
        "${env:ProgramFiles}\Microsoft SQL Server\Client SDK\ODBC\130\Tools\Binn\sqlcmd.exe",
        "${env:ProgramFiles(x86)}\Microsoft SQL Server\Client SDK\ODBC\130\Tools\Binn\sqlcmd.exe",
        "${env:ProgramFiles}\Microsoft SQL Server\110\Tools\Binn\sqlcmd.exe"
    )
    foreach ($c in $candidates) { if (Test-Path -LiteralPath $c -PathType Leaf) { return $c } }
    $found = Get-ChildItem -Path "${env:ProgramFiles}\Microsoft SQL Server\*\Tools\Binn\sqlcmd.exe" -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
    if ($found) { return $found.FullName }
    return $null
}

function Find-SqlLocalDb {
    $cmd = Get-Command sqllocaldb.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $found = Get-ChildItem -Path "${env:ProgramFiles}\Microsoft SQL Server\*\Tools\Binn\SqlLocalDB.exe" -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
    if ($found) { return $found.FullName }
    return $null
}

function New-OldBak {
    param([string]$Dir, [string]$Name, [int]$AgeDays)
    $p = Join-Path $Dir $Name
    Set-Content -LiteralPath $p -Value "copia-sintetica-previa" -Encoding ASCII
    (Get-Item -LiteralPath $p).LastWriteTime = (Get-Date).AddDays(-$AgeDays)
    return $p
}

function Grant-TestAce {
    param([string]$Path, [string]$Sid, [System.Security.AccessControl.FileSystemRights]$Rights, [switch]$Inherit)
    $acl = Get-Acl -LiteralPath $Path
    if ($Inherit) {
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule((New-Object System.Security.Principal.SecurityIdentifier($Sid)), $Rights,
            [System.Security.AccessControl.InheritanceFlags]"ContainerInherit, ObjectInherit", [System.Security.AccessControl.PropagationFlags]::None,
            [System.Security.AccessControl.AccessControlType]::Allow)
    } else {
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule((New-Object System.Security.Principal.SecurityIdentifier($Sid)), $Rights,
            [System.Security.AccessControl.AccessControlType]::Allow)
    }
    $acl.AddAccessRule($rule)
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Test-HasExplicitAce {
    param([string]$Path, [string]$Sid)
    return (@((Get-Acl -LiteralPath $Path).Access | Where-Object {
        -not $_.IsInherited -and $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value -eq $Sid
    }).Count -gt 0)
}

function Read-StatusJson {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json) } catch { return $null }
}

function Write-AlertConfig {
    param([string]$Path, [string]$Outbox)
    ([ordered]@{ OutboxDirectory = $Outbox } | ConvertTo-Json) | Set-Content -LiteralPath $Path -Encoding UTF8
}

function Set-ProtectedAdminDirectory {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
    $icacls = Join-Path $env:SystemRoot "System32\icacls.exe"
    $ownOut = & $icacls $Path "/setowner" "*S-1-5-32-544" "/C" "/Q" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "icacls /setowner fallo en '$Path': $($ownOut -join ' ')" }
    $inherit = [System.Security.AccessControl.InheritanceFlags]"ContainerInherit, ObjectInherit"
    $prop = [System.Security.AccessControl.PropagationFlags]::None
    $allow = [System.Security.AccessControl.AccessControlType]::Allow
    $sec = New-Object System.Security.AccessControl.DirectorySecurity
    $sec.SetOwner((New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-544")))
    $sec.SetAccessRuleProtection($true, $false)
    foreach ($sid in @("S-1-5-18", "S-1-5-32-544")) {
        $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
            (New-Object System.Security.Principal.SecurityIdentifier($sid)),
            [System.Security.AccessControl.FileSystemRights]::FullControl, $inherit, $prop, $allow)))
    }
    [System.IO.Directory]::SetAccessControl($Path, $sec)
}

function Set-TestOwner {
    param([string]$Path, [string]$Account)
    $icacls = Join-Path $env:SystemRoot "System32\icacls.exe"
    $out = & $icacls $Path "/setowner" $Account "/C" "/Q" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "icacls /setowner '$Account' fallo en '$Path': $($out -join ' ')" }
}

$scriptsDir   = Join-Path $RepoRoot "scripts"
$backupPs1    = Join-Path $scriptsDir "Backup-Database.ps1"
$registerPs1  = Join-Path $scriptsDir "Register-BackupTask.ps1"
$aclPs1       = Join-Path $scriptsDir "Set-BackupDirectoryAcl.ps1"
$alertPs1     = Join-Path $scriptsDir "Send-BackupAlert.ps1"
$drillSql     = Join-Path $scriptsDir "restore-drill.sql"
$schemaSql    = Join-Path $RepoRoot "database\SistemaGimnasio.sql"

# ---------------- Comprobacion previa: solo lectura, antes de crear carpetas, usuarios, tareas o instancias ----------------
$isAdmin = ([System.Security.Principal.WindowsPrincipal][System.Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Stop-DrillBeforeChanges -Reason "ISOLATION_NOT_VERIFIABLE" -Detail "Sin elevacion no se ven las tareas de SYSTEM ni las carpetas protegidas del respaldo; ejecute PowerShell como Administrador."
}
$hostMarkers = @()
try {
    $hostMarkers = @(Get-HostBackupMarkers)
} catch {
    Stop-DrillBeforeChanges -Reason "ISOLATION_NOT_VERIFIABLE" -Detail "No se pudo comprobar si el equipo tiene respaldo configurado: $($_.Exception.Message)"
}
if ($hostMarkers.Count -gt 0) {
    Stop-DrillBeforeChanges -Reason "HOST_BACKUP_CONFIGURED" -Detail "El equipo ya tiene respaldo configurado: $($hostMarkers -join '; '). Use un equipo de pruebas o ejecute el simulacro antes de registrar la tarea (Docs/OPERATIONS.md, seccion 2.1.1)."
}
if (-not [string]::IsNullOrWhiteSpace($ResultDirectory)) {
    foreach ($dir in (Get-HostBackupDirectories)) {
        if (Test-DrillPathOverlap -PathA $ResultDirectory -PathB $dir) {
            Stop-DrillBeforeChanges -Reason "RESULT_DIRECTORY_OVERLAP" -Detail "-ResultDirectory ('$ResultDirectory') se solapa con '$dir', reservado al respaldo real."
        }
    }
}

$baseTemp = if (-not [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP) -and (Test-Path -LiteralPath $env:RUNNER_TEMP)) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
$runId = [Guid]::NewGuid().ToString("N").Substring(0, 8)
$tempRoot = Join-Path $baseTemp ("GymBackupDrill_" + $runId)
New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
if ([string]::IsNullOrWhiteSpace($ResultDirectory)) { $ResultDirectory = Join-Path $baseTemp "backup-drill-results" }
New-Item -ItemType Directory -Path $ResultDirectory -Force | Out-Null

$currentSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$drillTaskPath = "\GymSystemCI\"
$realProgramDataDir = [Environment]::GetFolderPath('CommonApplicationData')
$script:drillProgramData = $null
$secureRoot = $tempRoot
$script:secureRootToRemove = $null
$script:ownerTestDirToRemove = $null
$script:stdUserToRemove = $null
$script:smbShareToRemove = $null
$stdUserName = $null
$stdUserSid = $null

$metrics = [ordered]@{
    runUtc              = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    rtoTargetMinutes    = $RtoTargetMinutes
    rpoTargetHours      = $RpoTargetHours
    targetsStatus       = "Propuestos en Docs/OPERATIONS.md; pendientes de aprobacion del responsable del gimnasio"
    liveExecuted        = $false
    sourceInstance      = $null
    destinationInstance = $null
    backupSeconds       = $null
    backupBytes         = $null
    rtoSeconds          = $null
    rpoSeconds          = $null
    rpoScheduleHours    = 24
    lostRowsMeasured    = $null
    tablesCompared      = $null
    scheduledTaskResult = $null
    scheduledTaskScope  = "Tarea de simulacro ejecutada como NT AUTHORITY\SYSTEM con fallo forzado de ACL; NO prueba permisos SQL de produccion (db_backupoperator + CREATE DATABASE ni NT SERVICE\MSSQL`$SQLEXPRESS01). Verificar con cuentas reales en el piloto (Docs/OPERATIONS.md)."
    s4uCheckScope       = "El caso S4U (A7e) se ejecuta bajo el contexto elevado del administrador del simulacro con una cuenta local de prueba deshabilitada: valida el paso de -TaskAccount y la comprobacion de ACL, pero NO ejecuta el proceso con el token real de inicio de sesion S4U ni prueba permisos efectivos de escritura en disco de esa cuenta. Verificar con la cuenta dedicada real en el piloto (Docs/OPERATIONS.md)."
}

$sqllocaldb = $null
$instancesCreated = New-Object System.Collections.Generic.List[string]
$script:installDirToRemove = $null

Write-Host "====================================================" -ForegroundColor Cyan
Write-Host " Simulacro medido de respaldo/restauracion (Issue #7)" -ForegroundColor Cyan
Write-Host " Repo: $RepoRoot | Admin: $isAdmin | RequireLive: $RequireLive" -ForegroundColor Cyan
Write-Host "====================================================" -ForegroundColor Cyan

try {
    if ($isAdmin) {
        $secureRoot = Join-Path $realProgramDataDir ("GymSystemCI_" + $runId)
        Set-ProtectedAdminDirectory -Path $secureRoot
        $script:secureRootToRemove = $secureRoot
        $script:drillProgramData = Join-Path $secureRoot "ProgramData"
        Set-ProtectedAdminDirectory -Path $script:drillProgramData
        $defaultAlertParent = Join-Path $script:drillProgramData "GymSystem"
        $defaultOutbox = Join-Path $defaultAlertParent "BackupAlerts"
        $defaultAlertJson = Join-Path $defaultAlertParent "backup-alert.json"
        Set-ProtectedAdminDirectory -Path $defaultAlertParent
        Set-ProtectedAdminDirectory -Path $defaultOutbox

        $stdUserName = "GymStd" + $runId
        $ephemeralKey = ConvertTo-SecureString ("G9!" + [Guid]::NewGuid().ToString("N").Substring(0, 14) + "aZ#") -AsPlainText -Force
        New-LocalUser -Name $stdUserName -Password $ephemeralKey -AccountNeverExpires -Description "Temporary standard user for backup drill CI" | Out-Null
        $script:stdUserToRemove = $stdUserName
        $usersGrp = Get-LocalGroup -SID "S-1-5-32-545" -ErrorAction SilentlyContinue
        if ($usersGrp) { Add-LocalGroupMember -Group $usersGrp -Member $stdUserName -ErrorAction SilentlyContinue }
        Disable-LocalUser -Name $stdUserName | Out-Null
        $stdUserSid = (New-Object System.Security.Principal.NTAccount($stdUserName)).Translate([System.Security.Principal.SecurityIdentifier]).Value
    }

    # =========================================================
    # A0. GYM_BACKUP_ALERT_CONFIG canario: apunta a un JSON valido con correo durante TODO el simulacro. Si algun
    #     subproceso lo heredara (p. ej. A6h), dejaria una alerta o un .eml en estas carpetas.
    # =========================================================
    Write-Host "`n--- A0: Configuracion canario en GYM_BACKUP_ALERT_CONFIG ---" -ForegroundColor Yellow
    $canaryOutbox = Join-Path $secureRoot "env_canary_outbox"
    $canaryPickup = Join-Path $secureRoot "env_canary_pickup"
    $canaryCfg = Join-Path $secureRoot "alert-config-env-canary.json"
    ([ordered]@{ OutboxDirectory = $canaryOutbox; Smtp = [ordered]@{ PickupDirectory = $canaryPickup; From = "respaldos@gimnasio.invalid"; To = @("responsable@gimnasio.invalid") } } | ConvertTo-Json -Depth 3) |
        Set-Content -LiteralPath $canaryCfg -Encoding UTF8
    Set-TestOwner -Path $canaryCfg -Account "*S-1-5-32-544"
    $env:GYM_BACKUP_ALERT_CONFIG = $canaryCfg
    $cc = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] canario", "-Message", "fallo sintetico") -InheritAlertConfigEnv
    $ccAlerts = @(Get-ChildItem -LiteralPath $canaryOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
    $ccEml = @(Get-ChildItem -LiteralPath $canaryPickup -Filter "*.eml" -ErrorAction SilentlyContinue)
    Assert-Check "Control: an inherited GYM_BACKUP_ALERT_CONFIG would deliver alert and e-mail (canary is live)" `
        ($cc.ExitCode -eq 0 -and $ccAlerts.Count -eq 1 -and $ccEml.Count -eq 1) "exit=$($cc.ExitCode), alertas=$($ccAlerts.Count), eml=$($ccEml.Count) out=$($cc.Text)"
    foreach ($d in @($canaryOutbox, $canaryPickup)) { if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force } }

    # =========================================================
    # A1. Register-BackupTask -WhatIf
    # =========================================================
    Write-Host "`n--- A1: Register-BackupTask.ps1 -WhatIf ---" -ForegroundColor Yellow
    $whatIfDir = Join-Path $tempRoot "whatif_target_no_debe_existir"
    $whatIfTaskName = "GymDrillWhatIf_$runId"
    $wi = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $whatIfDir, "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\", "-WhatIf")
    $planArgs = ($wi.Lines | Where-Object { $_ -match '^TASK_PLAN_ARGUMENTS=' } | Select-Object -First 1)
    $planOk = ($wi.ExitCode -eq 0) -and ($null -ne $planArgs) -and
              ($planArgs -match 'Backup-Database\.ps1') -and ($planArgs -match '-RequireRestrictedAcl') -and
              ($planArgs -match '-AllowedAclPrincipals') -and ($planArgs -match '-StatusPath') -and
              ($planArgs -match '-AlertScriptPath\s+"[^"]*Send-BackupAlert\.ps1"') -and ($planArgs -match '-LogPath') -and
              ($planArgs -match '-File\s+"[^"]*GymSystem\\Backup\\Backup-Database\.ps1"') -and (-not $planArgs.Contains($RepoRoot)) -and
              ($wi.Text -match 'PATH_PROTECTED=OK \(powershell\.exe\)') -and
              ($wi.Text -match 'TASK_PLAN_TRIGGER=Daily 23:15') -and ($wi.Text -match 'TASK_WHATIF=NO_CHANGES')
    Assert-Check "Register-BackupTask -WhatIf prints full task plan" $planOk `
        $(if ($planOk) { "Plan con Backup-Database.ps1, -RequireRestrictedAcl, -AllowedAclPrincipals, -StatusPath, -LogPath y Send-BackupAlert.ps1; disparador diario 23:15" } else { "exit=$($wi.ExitCode) out=$($wi.Text)" })
    Assert-Check "Register-BackupTask default plan keeps the machine fallback outbox (no -AlertFallbackOutboxDirectory in the task)" `
        (($null -ne $planArgs) -and ($planArgs -notmatch '-AlertFallbackOutboxDirectory') -and $wi.Text.Contains("TASK_PLAN_ALERT_OUTBOX=$defaultOutbox")) "args=$planArgs"
    $taskAbsent = $null -eq (Get-ScheduledTask -TaskName $whatIfTaskName -ErrorAction SilentlyContinue)
    $dirAbsent = -not (Test-Path -LiteralPath $whatIfDir)
    Assert-Check "Register-BackupTask -WhatIf changes nothing" ($taskAbsent -and $dirAbsent) `
        "tareaRegistrada=$(-not $taskAbsent), directorioCreado=$(-not $dirAbsent)"

    # A1b. sqlcmd en carpeta escribible por BUILTIN\Users -> registro rechazado
    $unsafeBin = Join-Path $tempRoot "unsafe_bin"
    New-Item -ItemType Directory -Path $unsafeBin -Force | Out-Null
    $unsafeSqlcmd = Join-Path $unsafeBin "sqlcmd.exe"
    Copy-Item -LiteralPath (Join-Path $env:SystemRoot "System32\whoami.exe") -Destination $unsafeSqlcmd
    Grant-TestAce -Path $unsafeBin -Sid "S-1-5-32-545" -Rights Modify -Inherit
    $unsafeInstall = Join-Path $tempRoot "unsafe_install_target"
    $us = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $whatIfDir, "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\",
        "-SqlcmdPath", $unsafeSqlcmd, "-InstallDirectory", $unsafeInstall, "-WhatIf")
    $usOk = ($us.ExitCode -ne 0) -and ($us.Text -match 'RUTA_NO_PROTEGIDA \(sqlcmd\.exe\)') -and ($us.Text -match 'S-1-5-32-545|Users|Usuarios') -and
            (-not (Test-Path -LiteralPath $unsafeInstall)) -and ($null -eq (Get-ScheduledTask -TaskName $whatIfTaskName -ErrorAction SilentlyContinue))
    Assert-Check "Register-BackupTask refuses sqlcmd.exe writable by non-admin users" $usOk "exit=$($us.ExitCode) out=$($us.Text)"

    # A1c. Directorio de instalacion bajo una carpeta que BUILTIN\Users controla -> registro rechazado
    $unsafeParent = Join-Path $tempRoot "unsafe_parent"
    New-Item -ItemType Directory -Path $unsafeParent -Force | Out-Null
    Grant-TestAce -Path $unsafeParent -Sid "S-1-5-32-545" -Rights FullControl -Inherit
    $unsafeInstall2 = Join-Path $unsafeParent "GymSystem\Backup"
    $ui = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $whatIfDir, "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\",
        "-InstallDirectory", $unsafeInstall2, "-WhatIf")
    $uiOk = ($ui.ExitCode -ne 0) -and ($ui.Text -match 'RUTA_NO_PROTEGIDA \(directorio de instalacion\)') -and (-not (Test-Path -LiteralPath $unsafeInstall2))
    Assert-Check "Register-BackupTask refuses an install directory whose parent is writable by non-admin users" $uiOk "exit=$($ui.ExitCode) out=$($ui.Text)"

    # A1d. Carpeta superior con DACL limpia (solo SYSTEM/Administradores) pero cuyo dueno es un usuario estandar -> RUTA_NO_PROTEGIDA
    if ($isAdmin -and $stdUserName) {
        $ownerParent = Join-Path $env:ProgramFiles ("GymSystemCI_Own_" + $runId)
        Set-ProtectedAdminDirectory -Path $ownerParent
        $script:ownerTestDirToRemove = $ownerParent
        $ownerBin = Join-Path $ownerParent "Binn"
        Set-ProtectedAdminDirectory -Path $ownerBin
        $ownerSqlcmd = Join-Path $ownerBin "sqlcmd.exe"
        Copy-Item -LiteralPath (Join-Path $env:SystemRoot "System32\whoami.exe") -Destination $ownerSqlcmd
        Set-TestOwner -Path $ownerParent -Account $stdUserName

        $ownerInstall = Join-Path $ownerParent "Backup"
        $uo1 = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $whatIfDir, "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\",
            "-InstallDirectory", $ownerInstall, "-WhatIf")
        $uo1Ok = ($uo1.ExitCode -ne 0) -and ($uo1.Text -match 'RUTA_NO_PROTEGIDA \(directorio de instalacion\)') -and
                 ($uo1.Text -match 'propietario no confiable') -and (-not (Test-Path -LiteralPath $ownerInstall))
        Assert-Check "Register-BackupTask refuses an install directory whose parent is owned by a standard user" $uo1Ok "exit=$($uo1.ExitCode) out=$($uo1.Text)"

        $uo2 = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $whatIfDir, "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\",
            "-SqlcmdPath", $ownerSqlcmd, "-WhatIf")
        $uo2Ok = ($uo2.ExitCode -ne 0) -and ($uo2.Text -match 'RUTA_NO_PROTEGIDA \(sqlcmd\.exe\)') -and
                 ($uo2.Text -match 'propietario no confiable')
        Assert-Check "Register-BackupTask refuses sqlcmd.exe whose ancestor directory is owned by a standard user" $uo2Ok "exit=$($uo2.ExitCode) out=$($uo2.Text)"
    }

    # A1e. Rutas solapadas: InstallDirectory como subcarpeta de BackupDirectory -> rechazado (RUTA_SOLAPADA)
    $overlapBk = Join-Path $secureRoot "overlap_backups"
    $overlapSub = Join-Path $overlapBk "InstalledCode"
    $ov = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $overlapBk, "-InstallDirectory", $overlapSub,
        "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\", "-WhatIf")
    $ovOk = ($ov.ExitCode -ne 0) -and ($ov.Text -match 'RUTA_SOLAPADA') -and (-not (Test-Path -LiteralPath $overlapSub))
    Assert-Check "Register-BackupTask refuses InstallDirectory inside BackupDirectory (-WhatIf)" $ovOk "exit=$($ov.ExitCode) out=$($ov.Text)"

    # =========================================================
    # A2. Register-BackupTask parametros invalidos
    # =========================================================
    Write-Host "`n--- A2: Register-BackupTask.ps1 valida parametros ---" -ForegroundColor Yellow
    $bad = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $whatIfDir, "-DailyAt", "25:99", "-WhatIf")
    Assert-Check "Register-BackupTask rejects invalid -DailyAt" ($bad.ExitCode -ne 0 -and $bad.Text -match 'HH:mm') "exit=$($bad.ExitCode)"
    $bad2 = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $whatIfDir, "-RetentionDays", "0", "-WhatIf")
    Assert-Check "Register-BackupTask rejects -RetentionDays 0" ($bad2.ExitCode -ne 0) "exit=$($bad2.ExitCode)"

    # =========================================================
    # A3. Set-BackupDirectoryAcl: deteccion, WhatIf y aplicacion de lista blanca
    # =========================================================
    Write-Host "`n--- A3: Set-BackupDirectoryAcl.ps1 ---" -ForegroundColor Yellow
    $aclDir = Join-Path $tempRoot "acl_allowlist"
    New-Item -ItemType Directory -Path $aclDir -Force | Out-Null
    $broadAcl = Get-Acl -LiteralPath $aclDir
    $broadAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
        (New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-545")),
        [System.Security.AccessControl.FileSystemRights]::ReadAndExecute,
        [System.Security.AccessControl.InheritanceFlags]"ContainerInherit, ObjectInherit",
        [System.Security.AccessControl.PropagationFlags]::None,
        [System.Security.AccessControl.AccessControlType]::Allow)))
    Set-Acl -LiteralPath $aclDir -AclObject $broadAcl

    $v1 = Invoke-PsFile -ScriptPath $aclPs1 -Arguments @("-Path", $aclDir, "-ServiceAccount", $currentSid, "-VerifyOnly")
    Assert-Check "Set-BackupDirectoryAcl -VerifyOnly detects BUILTIN\Users" ($v1.ExitCode -ne 0 -and $v1.Text -match 'ACL_RESTRICTED=FAIL' -and $v1.Text -match 'S-1-5-32-545') "exit=$($v1.ExitCode)"

    $w1 = Invoke-PsFile -ScriptPath $aclPs1 -Arguments @("-Path", $aclDir, "-ServiceAccount", $currentSid, "-WhatIf")
    $usersStill = @((Get-Acl -LiteralPath $aclDir).Access | Where-Object { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-32-545' }).Count -gt 0
    Assert-Check "Set-BackupDirectoryAcl -WhatIf leaves ACL untouched" ($w1.ExitCode -eq 0 -and $usersStill) "exit=$($w1.ExitCode), usersAun=$usersStill"

    $a1 = Invoke-PsFile -ScriptPath $aclPs1 -Arguments @("-Path", $aclDir, "-ServiceAccount", $currentSid)
    $aclAfter = Get-Acl -LiteralPath $aclDir
    $sidsAfter = @($aclAfter.Access | Where-Object { $_.AccessControlType -eq 'Allow' } | ForEach-Object { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } | Select-Object -Unique)
    $onlyAllowed = @($sidsAfter | Where-Object { @('S-1-5-18', 'S-1-5-32-544', $currentSid) -notcontains $_ }).Count -eq 0
    $aclApplied = ($a1.ExitCode -eq 0) -and ($a1.Text -match 'ACL_RESTRICTED=OK') -and $aclAfter.AreAccessRulesProtected -and $onlyAllowed -and ($sidsAfter -contains 'S-1-5-18') -and ($sidsAfter -contains 'S-1-5-32-544')
    Assert-Check "Set-BackupDirectoryAcl applies SYSTEM/Administrators/service-account allowlist without inheritance" $aclApplied `
        "exit=$($a1.ExitCode), protegida=$($aclAfter.AreAccessRulesProtected), SIDs=$($sidsAfter -join ',')"

    $v2 = Invoke-PsFile -ScriptPath $aclPs1 -Arguments @("-Path", $aclDir, "-ServiceAccount", $currentSid, "-VerifyOnly")
    Assert-Check "Set-BackupDirectoryAcl -VerifyOnly passes after apply" ($v2.ExitCode -eq 0) "exit=$($v2.ExitCode)"

    # A3b. Un .bak con ACE explicita de lectura para BUILTIN\Users (recepcion) dentro del destino restringido
    $leakDir = Join-Path $tempRoot "acl_leaky_bak"
    New-Item -ItemType Directory -Path $leakDir -Force | Out-Null
    $null = Invoke-PsFile -ScriptPath $aclPs1 -Arguments @("-Path", $leakDir, "-ServiceAccount", $currentSid)
    $leakOld = New-OldBak -Dir $leakDir -Name "SistemaGimnasio_Full_20250101_000000_leak0001.bak" -AgeDays 30
    $leakBak = New-OldBak -Dir $leakDir -Name "SistemaGimnasio_Full_20250102_000000_leak0002.bak" -AgeDays 2
    Grant-TestAce -Path $leakBak -Sid "S-1-5-32-545" -Rights Read
    $lv = Invoke-PsFile -ScriptPath $aclPs1 -Arguments @("-Path", $leakDir, "-ServiceAccount", $currentSid, "-VerifyOnly")
    Assert-Check "Set-BackupDirectoryAcl -VerifyOnly detects a .bak with explicit ACE for BUILTIN\Users" `
        ($lv.ExitCode -ne 0 -and $lv.Text -match 'ACL_RESTRICTED=FAIL' -and $lv.Text -match 'leak0002\.bak' -and $lv.Text -match 'explicita') "exit=$($lv.ExitCode)"

    $leakOutbox = Join-Path $secureRoot "leak_outbox"
    $leakCfg = Join-Path $secureRoot "alert-config-leak.json"
    Write-AlertConfig -Path $leakCfg -Outbox $leakOutbox
    $lb = Invoke-PsFile -ScriptPath $backupPs1 -Arguments @("-BackupDirectory", $leakDir, "-RequireRestrictedAcl", "-AllowedAclPrincipals", $currentSid,
        "-AlertScriptPath", $alertPs1, "-AlertConfigPath", $leakCfg)
    $leakAlerts = @(Get-ChildItem -LiteralPath $leakOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
    $leakAlertText = if ($leakAlerts.Count -gt 0) { Get-Content -LiteralPath $leakAlerts[0].FullName -Raw } else { "" }
    $lbOk = ($lb.ExitCode -ne 0) -and ($lb.Text -match 'ERROR DE SEGURIDAD DE DESTINO') -and ($lb.Text -match 'leak0002\.bak') -and
            (Test-Path -LiteralPath $leakOld) -and ($leakAlerts.Count -eq 1) -and ($leakAlertText -match 'leak0002\.bak')
    Assert-Check "Backup-Database fails closed and alerts when a .bak inside the destination has a foreign explicit ACE" $lbOk `
        "exit=$($lb.ExitCode), copiaConservada=$(Test-Path -LiteralPath $leakOld), alertas=$($leakAlerts.Count)"

    $lr = Invoke-PsFile -ScriptPath $aclPs1 -Arguments @("-Path", $leakDir, "-ServiceAccount", $currentSid)
    $lr2 = Invoke-PsFile -ScriptPath $aclPs1 -Arguments @("-Path", $leakDir, "-ServiceAccount", $currentSid, "-VerifyOnly")
    $repairOk = ($lr.ExitCode -eq 0) -and ($lr2.ExitCode -eq 0) -and (Test-Path -LiteralPath $leakBak) -and (-not (Test-HasExplicitAce -Path $leakBak -Sid "S-1-5-32-545"))
    Assert-Check "Set-BackupDirectoryAcl repairs files inside the destination (explicit foreign ACE removed, file kept)" $repairOk `
        "apply=$($lr.ExitCode), verify=$($lr2.ExitCode), aceUsers=$(Test-HasExplicitAce -Path $leakBak -Sid 'S-1-5-32-545')"

    # A3c. Un .bak cuyo dueno es un usuario estandar (sin ACE ajenas): -VerifyOnly y Backup-Database fallan; la reparacion fija propietario Administradores
    if ($isAdmin -and $stdUserName) {
        $ownDir = Join-Path $tempRoot "acl_owner_bak"
        New-Item -ItemType Directory -Path $ownDir -Force | Out-Null
        $null = Invoke-PsFile -ScriptPath $aclPs1 -Arguments @("-Path", $ownDir, "-ServiceAccount", $currentSid)
        $ownBak = New-OldBak -Dir $ownDir -Name "SistemaGimnasio_Full_20250104_000000_ownr0001.bak" -AgeDays 2
        Set-TestOwner -Path $ownBak -Account $stdUserName

        $ov1 = Invoke-PsFile -ScriptPath $aclPs1 -Arguments @("-Path", $ownDir, "-ServiceAccount", $currentSid, "-VerifyOnly")
        Assert-Check "Set-BackupDirectoryAcl -VerifyOnly fails when a .bak is owned by a standard user" `
            ($ov1.ExitCode -ne 0 -and $ov1.Text -match 'ACL_RESTRICTED=FAIL' -and $ov1.Text -match 'ownr0001\.bak' -and $ov1.Text -match 'propietario no permitido') `
            "exit=$($ov1.ExitCode) out=$($ov1.Text)"

        $ow1 = Invoke-PsFile -ScriptPath $aclPs1 -Arguments @("-Path", $ownDir, "-ServiceAccount", $currentSid, "-WhatIf")
        $ownerAfterWi = (Get-Acl -LiteralPath $ownBak).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
        Assert-Check "Set-BackupDirectoryAcl -WhatIf reports untrusted .bak owner without changing it" `
            ($ow1.ExitCode -eq 0 -and $ow1.Text -match 'propietario no permitido' -and $ownerAfterWi -eq $stdUserSid) `
            "exit=$($ow1.ExitCode), owner=$ownerAfterWi"

        $ownOutbox = Join-Path $secureRoot "own_outbox"
        $ownCfg = Join-Path $secureRoot "alert-config-own.json"
        Write-AlertConfig -Path $ownCfg -Outbox $ownOutbox
        $obk = Invoke-PsFile -ScriptPath $backupPs1 -Arguments @("-BackupDirectory", $ownDir, "-RequireRestrictedAcl", "-AllowedAclPrincipals", $currentSid,
            "-AlertScriptPath", $alertPs1, "-AlertConfigPath", $ownCfg)
        Assert-Check "Backup-Database fails closed when a .bak inside the destination is owned by a standard user" `
            ($obk.ExitCode -ne 0 -and $obk.Text -match 'ERROR DE SEGURIDAD DE DESTINO' -and $obk.Text -match 'ownr0001\.bak' -and $obk.Text -match 'propietario') `
            "exit=$($obk.ExitCode)"

        $or1 = Invoke-PsFile -ScriptPath $aclPs1 -Arguments @("-Path", $ownDir, "-ServiceAccount", $currentSid)
        $or2 = Invoke-PsFile -ScriptPath $aclPs1 -Arguments @("-Path", $ownDir, "-ServiceAccount", $currentSid, "-VerifyOnly")
        $repairedOwner = (Get-Acl -LiteralPath $ownBak).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
        $repairedDirOwner = (Get-Acl -LiteralPath $ownDir).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
        Assert-Check "Set-BackupDirectoryAcl repairs ownership to Administrators on folder and .bak files" `
            ($or1.ExitCode -eq 0 -and $or2.ExitCode -eq 0 -and $repairedOwner -eq 'S-1-5-32-544' -and $repairedDirOwner -eq 'S-1-5-32-544') `
            "apply=$($or1.ExitCode), verify=$($or2.ExitCode), bakOwner=$repairedOwner, dirOwner=$repairedDirOwner"
    }

    # =========================================================
    # A4. Backup-Database.ps1 con lista blanca
    # =========================================================
    Write-Host "`n--- A4: Backup-Database.ps1 -RequireRestrictedAcl -AllowedAclPrincipals ---" -ForegroundColor Yellow
    $okWi = Invoke-PsFile -ScriptPath $backupPs1 -Arguments @("-BackupDirectory", $aclDir, "-RequireRestrictedAcl", "-AllowedAclPrincipals", $currentSid, "-WhatIf")
    Assert-Check "Backup-Database accepts allowlisted destination" ($okWi.ExitCode -eq 0 -and $okWi.Text -match '\[ACL OK\] Solo SYSTEM, Administradores') "exit=$($okWi.ExitCode)"

    $extraAcl = Get-Acl -LiteralPath $aclDir
    $extraAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
        (New-Object System.Security.Principal.SecurityIdentifier("S-1-5-4")),
        [System.Security.AccessControl.FileSystemRights]::Read,
        [System.Security.AccessControl.AccessControlType]::Allow)))
    Set-Acl -LiteralPath $aclDir -AclObject $extraAcl
    $aclOld = New-OldBak -Dir $aclDir -Name "SistemaGimnasio_Full_20250101_000000_acl00001.bak" -AgeDays 30
    $denyOutbox = Join-Path $secureRoot "deny_outbox"
    $denyCfg = Join-Path $secureRoot "alert-config-deny.json"
    Write-AlertConfig -Path $denyCfg -Outbox $denyOutbox
    $deny = Invoke-PsFile -ScriptPath $backupPs1 -Arguments @("-BackupDirectory", $aclDir, "-RequireRestrictedAcl", "-AllowedAclPrincipals", $currentSid,
        "-AlertScriptPath", $alertPs1, "-AlertConfigPath", $denyCfg)
    $newBaks = @(Get-ChildItem -LiteralPath $aclDir -Filter "SistemaGimnasio_Full_*.bak" | Where-Object { $_.FullName -ne $aclOld })
    $denyAlerts = @(Get-ChildItem -LiteralPath $denyOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
    $denyAlertText = if ($denyAlerts.Count -gt 0) { Get-Content -LiteralPath $denyAlerts[0].FullName -Raw } else { "" }
    $denyOk = ($deny.ExitCode -ne 0) -and ($deny.Text -match 'ERROR DE SEGURIDAD DE DESTINO') -and ($deny.Text -match 'S-1-5-4') -and (Test-Path -LiteralPath $aclOld) -and ($newBaks.Count -eq 0) -and
              ($denyAlerts.Count -eq 1) -and ($denyAlertText -match 'ERROR DE SEGURIDAD DE DESTINO')
    Assert-Check "Backup-Database fails closed and delivers the alert when a non-allowlisted principal (INTERACTIVE) has access" $denyOk `
        "exit=$($deny.ExitCode), copiaPreviaConservada=$(Test-Path -LiteralPath $aclOld), nuevos=$($newBaks.Count), alertas=$($denyAlerts.Count)"

    # =========================================================
    # A5. Fallo -> alerta (estado, bandeja, bitacora, evento 1001) y copias conservadas
    # =========================================================
    Write-Host "`n--- A5: Fallo de respaldo produce alerta ---" -ForegroundColor Yellow
    $failDir = Join-Path $tempRoot "fail_alert"
    $failOutbox = Join-Path $secureRoot "fail_alert_outbox"
    New-Item -ItemType Directory -Path $failDir -Force | Out-Null
    $failOld = New-OldBak -Dir $failDir -Name "SistemaGimnasio_Full_20250101_000000_fail0001.bak" -AgeDays 30
    $failCfg = Join-Path $secureRoot "alert-config-fail.json"
    Write-AlertConfig -Path $failCfg -Outbox $failOutbox
    $failStatus = Join-Path $tempRoot "fail_status.json"
    $failLog = Join-Path $tempRoot "fail_backup.log"
    $failSince = (Get-Date).AddSeconds(-2)
    $fr = Invoke-PsFile -ScriptPath $backupPs1 -Arguments @("-BackupDirectory", $failDir, "-SqlcmdPath", "C:\inexistente\sqlcmd.exe",
        "-AlertScriptPath", $alertPs1, "-AlertConfigPath", $failCfg, "-StatusPath", $failStatus, "-LogPath", $failLog)
    Assert-Check "Missing sqlcmd fails the task (exit != 0)" ($fr.ExitCode -ne 0) "exit=$($fr.ExitCode)"
    Assert-Check "Missing sqlcmd preserves previous backups" (Test-Path -LiteralPath $failOld) "copia previa conservada=$(Test-Path -LiteralPath $failOld)"
    $fs = Read-StatusJson -Path $failStatus
    Assert-Check "Failure writes status file FAILED" ($null -ne $fs -and $fs.status -eq 'FAILED' -and $fs.detail -match 'sqlcmd') "status=$(if ($fs) { $fs.status } else { 'sin archivo' })"
    $alertFiles = @(Get-ChildItem -LiteralPath $failOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
    $alertText = if ($alertFiles.Count -gt 0) { Get-Content -LiteralPath $alertFiles[0].FullName -Raw } else { "" }
    Assert-Check "Failure delivers alert to the responsible outbox" ($alertFiles.Count -eq 1 -and $alertText -match 'ALERTA RESPALDO' -and $alertText -match 'conservaron') "alertas=$($alertFiles.Count)"
    $logText = if (Test-Path -LiteralPath $failLog) { Get-Content -LiteralPath $failLog -Raw } else { "" }
    Assert-Check "Failure is written to the backup log" ($logText -match '\[ERROR\]') "log=$([bool]$logText)"
    $failEvents = Get-FailureEvents -Since $failSince
    Assert-Check "Failure is recorded in Windows Event Log (Event ID 1001)" ($failEvents.Count -ge 1) "eventos=$($failEvents.Count)"

    # =========================================================
    # A6. Correo opcional sin secretos: fallo de envio, ACL/propietario de config y bandejas, TLS/SmtpClient y retencion real
    # =========================================================
    Write-Host "`n--- A6: Send-BackupAlert.ps1 (SMTP, ACL/propietario, SmtpClient, retencion, JSON faltante) ---" -ForegroundColor Yellow
    $mailOutbox = Join-Path $secureRoot "mail_outbox"
    $mailCfg = Join-Path $secureRoot "alert-config-mail.json"
    ([ordered]@{ OutboxDirectory = $mailOutbox; Smtp = [ordered]@{ Server = "127.0.0.1"; Port = 2599; From = "respaldos@gimnasio.invalid"; To = @("responsable@gimnasio.invalid") } } | ConvertTo-Json -Depth 3) |
        Set-Content -LiteralPath $mailCfg -Encoding UTF8
    $mr = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] prueba", "-Message", "fallo sintetico", "-ConfigPath", $mailCfg)
    $mailFiles = @(Get-ChildItem -LiteralPath $mailOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
    $mailText = if ($mailFiles.Count -gt 0) { Get-Content -LiteralPath $mailFiles[0].FullName -Raw } else { "" }
    Assert-Check "Optional SMTP alert keeps outbox copy and reports send failure (exit 2)" ($mr.ExitCode -eq 2 -and $mailText -match 'ENVIO_CORREO=FALLO') "exit=$($mr.ExitCode), archivos=$($mailFiles.Count)"

    # A6b. Configuracion danada (JSON truncado): la alerta se entrega igual en la bandeja de reserva protegida
    $brokenCfg = Join-Path $secureRoot "alert-config-broken.json"
    Set-Content -LiteralPath $brokenCfg -Value '{ "OutboxDirectory": "C:\\NoUsar", "Smtp": { "Server": "smtp' -Encoding UTF8
    $marker = "MARCA_" + [Guid]::NewGuid().ToString("N")
    $br = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] $marker", "-Message", "fallo sintetico", "-ConfigPath", $brokenCfg)
    $brFiles = @(Get-ChildItem -LiteralPath $defaultOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match $marker })
    $brText = if ($brFiles.Count -gt 0) { Get-Content -LiteralPath $brFiles[0].FullName -Raw } else { "" }
    Assert-Check "Corrupt alert config still delivers the local alert and records the config error (exit 3)" `
        ($br.ExitCode -eq 3 -and $brFiles.Count -eq 1 -and $brText -match 'CONFIG_ALERTA=ERROR' -and $br.Text -match 'BACKUP_ALERT_CONFIG=INVALID') "exit=$($br.ExitCode), alertas=$($brFiles.Count)"
    foreach ($f in $brFiles) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }

    # A6c. Autenticacion SMTP sin TLS: configuracion rechazada, nada enviado
    $noTlsOutbox = Join-Path $secureRoot "notls_outbox"
    $noTlsPickup = Join-Path $secureRoot "notls_pickup"
    $noTlsCfg = Join-Path $secureRoot "alert-config-notls.json"
    ([ordered]@{ OutboxDirectory = $noTlsOutbox; Smtp = [ordered]@{ Server = "127.0.0.1"; Port = 2599; UseSsl = $false; PickupDirectory = $noTlsPickup;
        From = "respaldos@gimnasio.invalid"; To = @("responsable@gimnasio.invalid"); SmtpAuthFile = (Join-Path $secureRoot "smtp-auth.clixml") } } | ConvertTo-Json -Depth 3) |
        Set-Content -LiteralPath $noTlsCfg -Encoding UTF8
    $nt = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] prueba", "-Message", "fallo sintetico", "-ConfigPath", $noTlsCfg)
    $ntFiles = @(Get-ChildItem -LiteralPath $noTlsOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
    $ntText = if ($ntFiles.Count -gt 0) { Get-Content -LiteralPath $ntFiles[0].FullName -Raw } else { "" }
    $ntEml = @(Get-ChildItem -LiteralPath $noTlsPickup -Filter "*.eml" -ErrorAction SilentlyContinue)
    Assert-Check "SMTP credentials without TLS are rejected (no mail sent, local alert kept)" `
        ($nt.ExitCode -eq 2 -and $ntText -match 'ENVIO_CORREO=RECHAZADO' -and $ntText -notmatch 'ENVIO_CORREO=FALLO' -and $ntEml.Count -eq 0) "exit=$($nt.ExitCode), eml=$($ntEml.Count)"

    # A6d. El correo va resumido: sin cuentas, identidades ni rutas; el detalle queda en la bandeja local
    $sumOutbox = Join-Path $secureRoot "summary_outbox"
    $sumPickup = Join-Path $secureRoot "summary_pickup"
    $sumCfg = Join-Path $secureRoot "alert-config-summary.json"
    ([ordered]@{ OutboxDirectory = $sumOutbox; Smtp = [ordered]@{ PickupDirectory = $sumPickup; From = "respaldos@gimnasio.invalid"; To = @("responsable@gimnasio.invalid") } } | ConvertTo-Json -Depth 3) |
        Set-Content -LiteralPath $sumCfg -Encoding UTF8
    $sensitive = 'Destino: D:\Backups\GymPrivado; acceso de NT SERVICE\MSSQL$SQLEXPRESS01 (S-1-5-21-1111-2222-3333-1001) y RECEPCION\operador1. Estado de copias y retencion: No se aplico retencion; las copias anteriores se conservaron intactas.'
    $sm = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] Fallo en respaldo de SistemaGimnasio (.\SQLEXPRESS01)", "-Message", $sensitive,
        "-ServerInstance", ".\SQLEXPRESS01", "-DatabaseName", "SistemaGimnasio", "-ConfigPath", $sumCfg, "-RetentionState", "INTACT")
    $eml = @(Get-ChildItem -LiteralPath $sumPickup -Filter "*.eml" -ErrorAction SilentlyContinue)
    $emlText = if ($eml.Count -gt 0) { Get-Content -LiteralPath $eml[0].FullName -Raw } else { "" }
    $sumLocal = @(Get-ChildItem -LiteralPath $sumOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
    $sumLocalText = if ($sumLocal.Count -gt 0) { Get-Content -LiteralPath $sumLocal[0].FullName -Raw } else { "" }
    $leaks = @('GymPrivado', 'MSSQL', 'S-1-5-21', 'operador1', 'SQLEXPRESS01', 'Backups') | Where-Object { $emlText -match [regex]::Escape($_) }
    $sumOk = ($sm.ExitCode -eq 0) -and ($eml.Count -eq 1) -and ($emlText -match 'Fallo en el respaldo programado') -and ($emlText -match 'backup-alert_') -and
             ($emlText -match 'no se elimino ninguna copia') -and (@($leaks).Count -eq 0) -and ($sumLocalText -match 'MSSQL\$SQLEXPRESS01') -and ($sumLocalText -match 'GymPrivado')
    Assert-Check "Alert e-mail is a summary without accounts, identities or paths (full detail only in local outbox)" $sumOk `
        "exit=$($sm.ExitCode), eml=$($eml.Count), fugas=[$(@($leaks) -join ', ')]"

    # A6e. Retencion parcial: el correo resumido NO afirma que se conservaron todas las copias; usa el estado real sin filtrar nombres
    $partOutbox = Join-Path $secureRoot "partial_outbox"
    $partPickup = Join-Path $secureRoot "partial_pickup"
    $partCfg = Join-Path $secureRoot "alert-config-partial.json"
    ([ordered]@{ OutboxDirectory = $partOutbox; Smtp = [ordered]@{ PickupDirectory = $partPickup; From = "respaldos@gimnasio.invalid"; To = @("responsable@gimnasio.invalid") } } | ConvertTo-Json -Depth 3) |
        Set-Content -LiteralPath $partCfg -Encoding UTF8
    $partialMsg = "Estado de copias y retencion: Retencion aplicada parcialmente antes del fallo. Copias eliminadas (1): SistemaGimnasio_Full_20250101_000000_borrada1.bak."
    $pm = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] fallo retencion", "-Message", $partialMsg, "-ConfigPath", $partCfg, "-RetentionState", "PARTIAL")
    $partEml = @(Get-ChildItem -LiteralPath $partPickup -Filter "*.eml" -ErrorAction SilentlyContinue)
    $partEmlText = if ($partEml.Count -gt 0) { Get-Content -LiteralPath $partEml[0].FullName -Raw } else { "" }
    $partOk = ($pm.ExitCode -eq 0) -and ($partEml.Count -eq 1) -and ($partEmlText -match 'parcial') -and
              ($partEmlText -notmatch 'no se eliminaron|no se elimino ninguna copia') -and ($partEmlText -notmatch 'borrada1\.bak')
    Assert-Check "Alert e-mail reflects partial retention accurately without claiming all backups were kept" $partOk `
        "exit=$($pm.ExitCode), eml=$($partEml.Count)"

    # A6f. Configuracion JSON implicita no confiable (%ProgramData%\GymSystem\backup-alert.json escribible por BUILTIN\Users): ignorada sin redirigir, alerta en bandeja de reserva protegida
    if ($isAdmin) {
        $evilOutbox = Join-Path $secureRoot "evil_redirect_outbox"
        $evilPickup = Join-Path $secureRoot "evil_redirect_pickup"
        $markerUntrusted = "MARCA_UNTRUSTED_" + [Guid]::NewGuid().ToString("N")
        try {
            ([ordered]@{ OutboxDirectory = $evilOutbox; Smtp = [ordered]@{ PickupDirectory = $evilPickup; From = "respaldos@gimnasio.invalid"; To = @("responsable@gimnasio.invalid") } } | ConvertTo-Json -Depth 3) |
                Set-Content -LiteralPath $defaultAlertJson -Encoding UTF8
            Grant-TestAce -Path $defaultAlertJson -Sid "S-1-5-32-545" -Rights Modify
            $uc = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] $markerUntrusted", "-Message", "fallo sintetico")
            $ucFallback = @(Get-ChildItem -LiteralPath $defaultOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match $markerUntrusted })
            $ucText = if ($ucFallback.Count -gt 0) { Get-Content -LiteralPath $ucFallback[0].FullName -Raw } else { "" }
            $evilFiles = @(Get-ChildItem -LiteralPath $evilOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
            $evilEmls = @(Get-ChildItem -LiteralPath $evilPickup -Filter "*.eml" -ErrorAction SilentlyContinue)
            $ucOk = ($uc.ExitCode -eq 3) -and ($uc.Text -match 'BACKUP_ALERT_CONFIG=UNTRUSTED') -and ($evilFiles.Count -eq 0) -and ($evilEmls.Count -eq 0) -and
                    ($ucFallback.Count -eq 1) -and ($ucText -match 'CONFIG_ALERTA=ERROR') -and ($ucText -match 'no confiable')
            Assert-Check "Untrusted implicit alert JSON is ignored (no redirect/SMTP), delivered to protected fallback outbox (exit 3)" $ucOk `
                "exit=$($uc.ExitCode), evilOut=$($evilFiles.Count), evilEml=$($evilEmls.Count), fallback=$($ucFallback.Count)"
            foreach ($f in $ucFallback) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
        } finally {
            Remove-Item -LiteralPath $defaultAlertJson -Force -ErrorAction SilentlyContinue
        }

        # A6g. Bandeja configurada no confiable (escribible por BUILTIN\Users): ignorada, cae a la bandeja de reserva protegida (exit 3)
        $unsafeOutbox = Join-Path $secureRoot "unsafe_cfg_outbox"
        New-Item -ItemType Directory -Path $unsafeOutbox -Force | Out-Null
        Grant-TestAce -Path $unsafeOutbox -Sid "S-1-5-32-545" -Rights Modify -Inherit
        $unsafeObCfg = Join-Path $secureRoot "alert-config-unsafe-outbox.json"
        Write-AlertConfig -Path $unsafeObCfg -Outbox $unsafeOutbox
        $markerOb = "MARCA_UNSAFE_OB_" + [Guid]::NewGuid().ToString("N")
        $uo = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] $markerOb", "-Message", "fallo sintetico", "-ConfigPath", $unsafeObCfg)
        $unsafeWritten = @(Get-ChildItem -LiteralPath $unsafeOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
        $uoFallback = @(Get-ChildItem -LiteralPath $defaultOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match $markerOb })
        $uoText = if ($uoFallback.Count -gt 0) { Get-Content -LiteralPath $uoFallback[0].FullName -Raw } else { "" }
        $uoOk = ($uo.ExitCode -eq 3) -and ($uo.Text -match 'BACKUP_ALERT_OUTBOX=FALLBACK') -and ($unsafeWritten.Count -eq 0) -and
                ($uoFallback.Count -eq 1) -and ($uoText -match 'BANDEJA_ALERTA=ERROR')
        Assert-Check "Untrusted configured alert outbox is rejected and falls back to protected fallback outbox (exit 3)" $uoOk `
            "exit=$($uo.ExitCode), unsafeWritten=$($unsafeWritten.Count), fallback=$($uoFallback.Count)"
        foreach ($f in $uoFallback) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }

        # A6h. Bandeja de reserva no confiable: falla cerrado (exit 4) sin escribir en ella
        $markerBadFb = "MARCA_BAD_FB_" + [Guid]::NewGuid().ToString("N")
        try {
            Grant-TestAce -Path $defaultOutbox -Sid "S-1-5-32-545" -Rights Modify -Inherit
            $fb = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] $markerBadFb", "-Message", "fallo sintetico")
            $fbWritten = @(Get-ChildItem -LiteralPath $defaultOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match $markerBadFb })
            Assert-Check "Untrusted fallback alert outbox fails closed (exit 4, nothing written)" `
                ($fb.ExitCode -eq 4 -and $fb.Text -match 'BACKUP_ALERT_OUTBOX=UNTRUSTED' -and $fbWritten.Count -eq 0) `
                "exit=$($fb.ExitCode), written=$($fbWritten.Count)"
        } finally {
            Set-ProtectedAdminDirectory -Path $defaultOutbox
        }

        # A6i. Verificacion de permiso de escritura de la cuenta de la tarea en la bandeja
        if ($stdUserName) {
            $taskAcctOb = Join-Path $secureRoot "task_acct_outbox"
            Set-ProtectedAdminDirectory -Path $taskAcctOb
            $taskAcctCfg = Join-Path $secureRoot "alert-config-taskacct.json"
            Write-AlertConfig -Path $taskAcctCfg -Outbox $taskAcctOb
            $noWrite = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] sin escritura", "-Message", "fallo sintetico", "-ConfigPath", $taskAcctCfg, "-TaskAccount", $stdUserName)
            $noWriteFiles = @(Get-ChildItem -LiteralPath $taskAcctOb -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
            Assert-Check "Send-BackupAlert rejects outbox where the task account lacks write permission" `
                ($noWrite.ExitCode -eq 4 -and $noWrite.Text -match 'no tiene permiso de escritura' -and $noWriteFiles.Count -eq 0) `
                "exit=$($noWrite.ExitCode), files=$($noWriteFiles.Count)"

            Grant-TestAce -Path $taskAcctOb -Sid $stdUserSid -Rights Modify -Inherit
            $withWrite = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] con escritura", "-Message", "fallo sintetico", "-ConfigPath", $taskAcctCfg, "-TaskAccount", $stdUserName)
            $withWriteFiles = @(Get-ChildItem -LiteralPath $taskAcctOb -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
            Assert-Check "Send-BackupAlert accepts protected outbox once the task account is granted write permission" `
                ($withWrite.ExitCode -eq 0 -and $withWriteFiles.Count -eq 1) `
                "exit=$($withWrite.ExitCode), files=$($withWriteFiles.Count)"
        }
    }

    # =========================================================
    # A7. Deuda #41: junctions, JSON de alertas no confiable, bandeja solapada con el destino, S4U y OutboxDirectory invalido
    # =========================================================
    Write-Host "`n--- A7: Deuda #41 (rutas equivalentes, origen de configuracion, bandeja, cuenta de tarea, ruta invalida) ---" -ForegroundColor Yellow
    # A7a. Una junction hacia el destino no elude el rechazo de rutas solapadas (comparacion por ruta final)
    $jReal = Join-Path $secureRoot "junction_real_backups"
    $jAlias = Join-Path $secureRoot "junction_alias"
    New-Item -ItemType Directory -Path $jReal -Force | Out-Null
    $null = New-Item -ItemType Junction -Path $jAlias -Target $jReal -ErrorAction Stop
    $jInstall = Join-Path $jAlias "InstalledCode"
    $jv = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $jReal, "-InstallDirectory", $jInstall,
        "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\", "-WhatIf")
    Assert-Check "Register-BackupTask refuses InstallDirectory reaching BackupDirectory through a junction (RUTA_SOLAPADA)" `
        (($jv.ExitCode -ne 0) -and ($jv.Text -match 'RUTA_SOLAPADA') -and (-not (Test-Path -LiteralPath (Join-Path $jReal "InstalledCode")))) "exit=$($jv.ExitCode) out=$($jv.Text)"
    $jv2 = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $jAlias, "-InstallDirectory", $jReal,
        "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\", "-WhatIf")
    Assert-Check "Register-BackupTask refuses InstallDirectory equal to BackupDirectory under another name (junction)" `
        (($jv2.ExitCode -ne 0) -and ($jv2.Text -match 'RUTA_SOLAPADA')) "exit=$($jv2.ExitCode) out=$($jv2.Text)"

    # A7b. JSON de alertas de origen modificable por usuarios no administradores: rechazado ANTES de leerlo
    $unsafeCfgDir = Join-Path $tempRoot "unsafe_cfg_dir"
    New-Item -ItemType Directory -Path $unsafeCfgDir -Force | Out-Null
    Grant-TestAce -Path $unsafeCfgDir -Sid "S-1-5-32-545" -Rights Modify -Inherit
    $unsafeCfg = Join-Path $unsafeCfgDir "backup-alert.json"
    Write-AlertConfig -Path $unsafeCfg -Outbox (Join-Path $tempRoot "redirigida_no_debe_existir")
    $uc = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $whatIfDir, "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\",
        "-AlertConfigPath", $unsafeCfg, "-WhatIf")
    Assert-Check "Register-BackupTask refuses an alert config writable by non-admin users (CONFIG_NO_CONFIABLE)" `
        (($uc.ExitCode -ne 0) -and ($uc.Text -match 'CONFIG_NO_CONFIABLE') -and ($uc.Text -notmatch 'TASK_PLAN_ARGUMENTS')) "exit=$($uc.ExitCode) out=$($uc.Text)"

    if ($isAdmin) {
        # A7b2. Ruta protegida que llega al JSON por una junction hacia una carpeta escribible: se verifica la ruta final
        $cfgJunction = Join-Path $secureRoot "cfg_junction"
        $null = New-Item -ItemType Junction -Path $cfgJunction -Target $unsafeCfgDir -ErrorAction Stop
        $ucj = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $whatIfDir, "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\",
            "-AlertConfigPath", (Join-Path $cfgJunction "backup-alert.json"), "-WhatIf")
        Assert-Check "Register-BackupTask refuses an alert config reached through a junction to a user-writable folder" `
            (($ucj.ExitCode -ne 0) -and ($ucj.Text -match 'CONFIG_NO_CONFIABLE')) "exit=$($ucj.ExitCode) out=$($ucj.Text)"

        # A7b3. JSON y su carpeta directa estan protegidos (solo SYSTEM/Administradores) y la junction vive bajo una ruta
        # protegida, pero un ANCESTRO de la ruta fisica permite reemplazarla: solo falla si se comprueba la ruta final.
        $physUnsafeAncestor = Join-Path $tempRoot "phys_unsafe_ancestor"
        New-Item -ItemType Directory -Path $physUnsafeAncestor -Force | Out-Null
        Grant-TestAce -Path $physUnsafeAncestor -Sid "S-1-5-32-545" -Rights FullControl -Inherit
        $physProtectedLeaf = Join-Path $physUnsafeAncestor "protected_cfg_leaf"
        Set-ProtectedAdminDirectory -Path $physProtectedLeaf
        $physProtectedJson = Join-Path $physProtectedLeaf "backup-alert.json"
        Write-AlertConfig -Path $physProtectedJson -Outbox (Join-Path $secureRoot "phys_anc_outbox")
        Set-TestOwner -Path $physProtectedJson -Account "*S-1-5-32-544"
        $cfgAncJunction = Join-Path $secureRoot "cfg_ancestor_junction"
        $null = New-Item -ItemType Junction -Path $cfgAncJunction -Target $physProtectedLeaf -ErrorAction Stop
        $ucja = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $whatIfDir, "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\",
            "-AlertConfigPath", (Join-Path $cfgAncJunction "backup-alert.json"), "-WhatIf")
        Assert-Check "Register-BackupTask refuses a protected alert config whose physical path ancestor grants replace access (final-path check)" `
            (($ucja.ExitCode -ne 0) -and ($ucja.Text -match 'CONFIG_NO_CONFIABLE') -and ($ucja.Text -match 'ruta final') -and ($ucja.Text -match 'phys_unsafe_ancestor')) `
            "exit=$($ucja.ExitCode) out=$($ucja.Text)"

        # A7b4. JSON valido guardado en UTF-16LE con BOM (como Out-File en PowerShell 5.1): aceptado, parseado y utilizable
        $utf16Outbox = Join-Path $secureRoot "utf16_outbox"
        $utf16Cfg = Join-Path $secureRoot "alert-config-utf16le.json"
        ([ordered]@{ OutboxDirectory = $utf16Outbox } | ConvertTo-Json) | Out-File -FilePath $utf16Cfg -Encoding Unicode
        Set-TestOwner -Path $utf16Cfg -Account "*S-1-5-32-544"
        $utf16Bytes = [System.IO.File]::ReadAllBytes($utf16Cfg)
        $hasUtf16LeBom = ($utf16Bytes.Length -ge 2) -and ($utf16Bytes[0] -eq 0xFF) -and ($utf16Bytes[1] -eq 0xFE)
        $u16 = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $whatIfDir, "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\",
            "-AlertConfigPath", $utf16Cfg, "-WhatIf")
        $u16OutboxLine = ($u16.Lines | Where-Object { $_ -match '^TASK_PLAN_ALERT_OUTBOX=' } | Select-Object -First 1)
        Assert-Check "Register-BackupTask accepts a valid UTF-16LE (Out-File) alert config and reads its OutboxDirectory" `
            ($hasUtf16LeBom -and ($u16.ExitCode -eq 0) -and ($null -ne $u16OutboxLine) -and $u16OutboxLine.Contains($utf16Outbox)) `
            "bom=$hasUtf16LeBom, exit=$($u16.ExitCode), outboxes=$u16OutboxLine, out=$($u16.Text)"

        $utf16OverlapCfg = Join-Path $secureRoot "alert-config-utf16le-overlap.json"
        ([ordered]@{ OutboxDirectory = $jReal } | ConvertTo-Json) | Out-File -FilePath $utf16OverlapCfg -Encoding Unicode
        Set-TestOwner -Path $utf16OverlapCfg -Account "*S-1-5-32-544"
        $u16Ov = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $jReal, "-InstallDirectory", (Join-Path $tempRoot "inst_u16"),
            "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\", "-AlertConfigPath", $utf16OverlapCfg, "-WhatIf")
        Assert-Check "Register-BackupTask rejects a UTF-16LE alert config whose OutboxDirectory overlaps BackupDirectory" `
            (($u16Ov.ExitCode -ne 0) -and ($u16Ov.Text -match 'RUTA_SOLAPADA: -BackupDirectory')) "exit=$($u16Ov.ExitCode) out=$($u16Ov.Text)"

        $a7SafeBin = Join-Path $secureRoot "a7_safe_bin"
        Set-ProtectedAdminDirectory -Path $a7SafeBin
        $a7SafeSqlcmd = Join-Path $a7SafeBin "sqlcmd.exe"
        Copy-Item -LiteralPath (Join-Path $env:SystemRoot "System32\whoami.exe") -Destination $a7SafeSqlcmd
        Set-TestOwner -Path $a7SafeSqlcmd -Account "*S-1-5-32-544"

        # A7b5. Registro REAL con los dos origenes UTF-16LE (con BOM de Out-File y sin BOM): la copia instalada queda en
        # UTF-8 con BOM (Get-Content de PowerShell 5.1 la lee sin degradarla a ANSI) y Send-BackupAlert entrega desde ella.
        $utf16NoBomOutbox = Join-Path $secureRoot "utf16_nobom_outbox"
        $utf16NoBomCfg = Join-Path $secureRoot "alert-config-utf16le-nobom.json"
        $utf16NoBomJson = ([ordered]@{ OutboxDirectory = $utf16NoBomOutbox } | ConvertTo-Json)
        $utf16NoBomRaw = (New-Object System.Text.UnicodeEncoding($false, $false)).GetBytes($utf16NoBomJson)
        [System.IO.File]::WriteAllBytes($utf16NoBomCfg, $utf16NoBomRaw)
        Set-TestOwner -Path $utf16NoBomCfg -Account "*S-1-5-32-544"
        $hasNoBomUtf16Le = ($utf16NoBomRaw.Length -ge 2) -and ($utf16NoBomRaw[0] -ne 0xFF) -and ($utf16NoBomRaw[0] -ne 0x00) -and ($utf16NoBomRaw[1] -eq 0x00)
        foreach ($u16Case in @(
            @{ Label = "UTF-16LE (Out-File, BOM)"; Id = "bom"; Config = $utf16Cfg; Outbox = $utf16Outbox; SourceOk = $hasUtf16LeBom },
            @{ Label = "BOM-less UTF-16LE"; Id = "nobom"; Config = $utf16NoBomCfg; Outbox = $utf16NoBomOutbox; SourceOk = $hasNoBomUtf16Le })) {
            $u16TaskName = "GymDrillU16$($u16Case.Id)_$runId"
            $u16Inst = Join-Path $secureRoot "u16_$($u16Case.Id)_inst"
            try {
                $u16Reg = Invoke-DrillRegistration -TaskName $u16TaskName -Arguments @("-BackupDirectory", (Join-Path $tempRoot "u16_$($u16Case.Id)_bk"),
                    "-LogDirectory", (Join-Path $tempRoot "u16_$($u16Case.Id)_log"), "-InstallDirectory", $u16Inst,
                    "-NoSqlServiceAccount", "-SqlcmdPath", $a7SafeSqlcmd, "-AlertConfigPath", $u16Case.Config)
                $u16Installed = Join-Path $u16Inst "backup-alert.json"
                $u16Bytes = if (Test-Path -LiteralPath $u16Installed -PathType Leaf) { [System.IO.File]::ReadAllBytes($u16Installed) } else { @() }
                $u16Utf8Bom = ($u16Bytes.Length -ge 3) -and ($u16Bytes[0] -eq 0xEF) -and ($u16Bytes[1] -eq 0xBB) -and ($u16Bytes[2] -eq 0xBF)
                Assert-Check "Register-BackupTask installs a $($u16Case.Label) alert config as UTF-8 with BOM" `
                    ($u16Case.SourceOk -and ($u16Reg.ExitCode -eq 0) -and $u16Utf8Bom) "origen=$($u16Case.SourceOk), exit=$($u16Reg.ExitCode), installedUtf8Bom=$u16Utf8Bom out=$($u16Reg.Text)"
                $u16Alert = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] utf16le", "-Message", "fallo sintetico", "-ConfigPath", $u16Installed)
                $u16Files = @(Get-ChildItem -LiteralPath $u16Case.Outbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
                Assert-Check "Send-BackupAlert (PS 5.1) delivers from the installed copy of a $($u16Case.Label) config" `
                    (($u16Alert.ExitCode -eq 0) -and ($u16Files.Count -eq 1)) "exit=$($u16Alert.ExitCode), archivos=$($u16Files.Count) out=$($u16Alert.Text)"
            } finally {
                Remove-DrillTasks -NamePattern $u16TaskName
            }
        }

        # A7c. Bandeja configurada igual al destino (directo y por junction): rechazada, el servicio SQL no pierde la escritura
        $sameCfg = Join-Path $secureRoot "alert-config-same.json"
        Write-AlertConfig -Path $sameCfg -Outbox $jReal
        $so = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $jReal, "-InstallDirectory", (Join-Path $tempRoot "inst_same"),
            "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\", "-AlertConfigPath", $sameCfg, "-WhatIf")
        Assert-Check "Register-BackupTask refuses an alert outbox equal to BackupDirectory (RUTA_SOLAPADA)" `
            (($so.ExitCode -ne 0) -and ($so.Text -match 'RUTA_SOLAPADA: -BackupDirectory') -and ($so.Text -match 'bandeja')) "exit=$($so.ExitCode) out=$($so.Text)"
        $aliasCfg = Join-Path $secureRoot "alert-config-alias.json"
        Write-AlertConfig -Path $aliasCfg -Outbox (Join-Path $jAlias "alertas")
        $sa = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $jReal, "-InstallDirectory", (Join-Path $tempRoot "inst_alias"),
            "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\", "-AlertConfigPath", $aliasCfg, "-WhatIf")
        Assert-Check "Register-BackupTask refuses an alert outbox inside BackupDirectory reached through a junction" `
            (($sa.ExitCode -ne 0) -and ($sa.Text -match 'RUTA_SOLAPADA: -BackupDirectory')) "exit=$($sa.ExitCode) out=$($sa.Text)"

        # A7c2. Ni el destino (GymBackups) ni la bandeja con forma de nombre corto 8.3 (GYMBAC~1) existen aun:
        # si no se rechaza o re-verifica antes de aplicar ACL, NTFS puede asignar GYMBAC~1 al destino al crearlo y
        # la ACL de alertas borraria el permiso del servicio SQL sobre el destino.
        $s83Parent = Join-Path $secureRoot "s83_overlap"
        Set-ProtectedAdminDirectory -Path $s83Parent
        $s83Backup = Join-Path $s83Parent "GymBackups"
        $s83ShortOutbox = Join-Path $s83Parent "GYMBAC~1"
        $s83ShortNested = Join-Path $s83ShortOutbox "alertas"
        $s83Cfg = Join-Path $secureRoot "alert-config-s83.json"
        Write-AlertConfig -Path $s83Cfg -Outbox $s83ShortOutbox
        $s83NestedCfg = Join-Path $secureRoot "alert-config-s83-nested.json"
        Write-AlertConfig -Path $s83NestedCfg -Outbox $s83ShortNested
        $s83Wi = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $s83Backup, "-InstallDirectory", (Join-Path $secureRoot "s83_inst_wi"),
            "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\", "-AlertConfigPath", $s83Cfg, "-WhatIf")
        Assert-Check "Register-BackupTask refuses non-existent 8.3 short-name outbox (GYMBAC~1) alongside non-existent GymBackups (-WhatIf)" `
            (($s83Wi.ExitCode -ne 0) -and ($s83Wi.Text -match 'RUTA_INVALIDA|RUTA_SOLAPADA') -and (-not (Test-Path -LiteralPath $s83Backup)) -and (-not (Test-Path -LiteralPath $s83ShortOutbox))) `
            "exit=$($s83Wi.ExitCode) out=$($s83Wi.Text)"
        $s83NestedWi = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $s83Backup, "-InstallDirectory", (Join-Path $secureRoot "s83_inst_wi2"),
            "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\", "-AlertConfigPath", $s83NestedCfg, "-WhatIf")
        Assert-Check "Register-BackupTask refuses nested non-existent 8.3 short-name outbox (GYMBAC~1\alertas) (-WhatIf)" `
            (($s83NestedWi.ExitCode -ne 0) -and ($s83NestedWi.Text -match 'RUTA_INVALIDA|RUTA_SOLAPADA')) "exit=$($s83NestedWi.ExitCode) out=$($s83NestedWi.Text)"

        $s83TaskName = "GymDrillS83_$runId"
        $s83InstReal = Join-Path $secureRoot "s83_inst_real"
        $s83RealArgs = @("-BackupDirectory", $s83Backup, "-LogDirectory", (Join-Path $tempRoot "s83_logs"), "-InstallDirectory", $s83InstReal,
            "-SqlcmdPath", $a7SafeSqlcmd, "-AlertConfigPath", $s83Cfg)
        if ($stdUserName) { $s83RealArgs += @("-SqlServiceAccount", $stdUserName) } else { $s83RealArgs += "-NoSqlServiceAccount" }
        $s83Real = Invoke-DrillRegistration -TaskName $s83TaskName -Arguments $s83RealArgs
        $s83Task = Get-DrillTasks -NamePattern $s83TaskName | Select-Object -First 1
        Remove-DrillTasks -NamePattern $s83TaskName
        Assert-Check "Real registration aborts (no task, no ACL overwrite) for non-existent GymBackups + GYMBAC~1" `
            (($s83Real.ExitCode -ne 0) -and ($s83Real.Text -match 'RUTA_INVALIDA|RUTA_SOLAPADA') -and ($null -eq $s83Task) -and (-not (Test-Path -LiteralPath $s83Backup)) -and (-not (Test-Path -LiteralPath $s83InstReal))) `
            "exit=$($s83Real.ExitCode), taskPresent=$($null -ne $s83Task), bkExists=$(Test-Path -LiteralPath $s83Backup) out=$($s83Real.Text)"

        # A7c3. Caso que supera la validacion previa (sin alias 8.3 ni ruta textual/DOS equivalente) y solo se detecta
        # en la segunda verificacion post-creacion previa a ACL (Register-BackupTask.ps1) por identidad de archivo:
        # destino local inexistente (C:\...\GymBackupsPost) y bandeja por un recurso compartido temporal propio
        # (\\localhost\GymDrill_<id>\GymBackupsPost): no depende de que el recurso administrativo C$ este habilitado.
        $postParent = Join-Path $secureRoot "post_create_overlap"
        Set-ProtectedAdminDirectory -Path $postParent
        $postBackup = Join-Path $postParent "GymBackupsPost"
        $postShare = "GymDrill_$runId"
        $adminsName = (New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-544")).Translate([System.Security.Principal.NTAccount]).Value
        $null = New-SmbShare -Name $postShare -Path $postParent -FullAccess $adminsName -Temporary -ErrorAction Stop
        $script:smbShareToRemove = $postShare
        $postUncOutbox = "\\localhost\$postShare\GymBackupsPost"
        $postUncNested = "$postUncOutbox\alertas"
        $postCfg = Join-Path $secureRoot "alert-config-postcreate.json"
        Write-AlertConfig -Path $postCfg -Outbox $postUncOutbox
        Set-TestOwner -Path $postCfg -Account "*S-1-5-32-544"
        $postNestedCfg = Join-Path $secureRoot "alert-config-postcreate-nested.json"
        Write-AlertConfig -Path $postNestedCfg -Outbox $postUncNested
        Set-TestOwner -Path $postNestedCfg -Account "*S-1-5-32-544"
        $postTaskName = "GymDrillPost_$runId"
        $postInst = Join-Path $secureRoot "post_inst_real"
        $postLog = Join-Path $tempRoot "post_logs"
        $postArgs = @("-BackupDirectory", $postBackup, "-LogDirectory", $postLog, "-InstallDirectory", $postInst,
            "-SqlcmdPath", $a7SafeSqlcmd, "-AlertConfigPath", $postCfg)
        if ($stdUserName) { $postArgs += @("-SqlServiceAccount", $stdUserName) } else { $postArgs += "-NoSqlServiceAccount" }
        $postReal = Invoke-DrillRegistration -TaskName $postTaskName -Arguments $postArgs
        $postTask = Get-DrillTasks -NamePattern $postTaskName | Select-Object -First 1
        Remove-DrillTasks -NamePattern $postTaskName
        Assert-Check "Post-creation pre-ACL check catches local vs UNC loopback overlap (same folder) and rolls back empty dirs" `
            (($postReal.ExitCode -ne 0) -and ($postReal.Text -match 'RUTA_SOLAPADA: -BackupDirectory') -and
             ($postReal.Text -match 'verificacion post-creacion previa a ACL') -and ($null -eq $postTask) -and
             (-not (Test-Path -LiteralPath $postBackup)) -and (-not (Test-Path -LiteralPath $postInst))) `
            "exit=$($postReal.ExitCode), taskPresent=$($null -ne $postTask), bkExists=$(Test-Path -LiteralPath $postBackup), instExists=$(Test-Path -LiteralPath $postInst) out=$($postReal.Text)"

        $postNestedInst = Join-Path $secureRoot "post_inst_nested"
        $postNestedLog = Join-Path $tempRoot "post_logs_nested"
        $postNestedArgs = @("-BackupDirectory", $postBackup, "-LogDirectory", $postNestedLog, "-InstallDirectory", $postNestedInst,
            "-SqlcmdPath", $a7SafeSqlcmd, "-AlertConfigPath", $postNestedCfg)
        if ($stdUserName) { $postNestedArgs += @("-SqlServiceAccount", $stdUserName) } else { $postNestedArgs += "-NoSqlServiceAccount" }
        $postNestedReal = Invoke-DrillRegistration -TaskName $postTaskName -Arguments $postNestedArgs
        $postNestedTask = Get-DrillTasks -NamePattern $postTaskName | Select-Object -First 1
        Remove-DrillTasks -NamePattern $postTaskName
        Assert-Check "Post-creation pre-ACL check catches local vs UNC loopback nested outbox overlap and rolls back empty dirs" `
            (($postNestedReal.ExitCode -ne 0) -and ($postNestedReal.Text -match 'RUTA_SOLAPADA: -BackupDirectory') -and
             ($postNestedReal.Text -match 'verificacion post-creacion previa a ACL') -and ($null -eq $postNestedTask) -and
             (-not (Test-Path -LiteralPath $postBackup)) -and (-not (Test-Path -LiteralPath $postNestedInst))) `
            "exit=$($postNestedReal.ExitCode), taskPresent=$($null -ne $postNestedTask), bkExists=$(Test-Path -LiteralPath $postBackup), instExists=$(Test-Path -LiteralPath $postNestedInst) out=$($postNestedReal.Text)"

        # A7c4. Bandeja de reserva por defecto (%ProgramData%\GymSystem\BackupAlerts, aqui redirigido): el registro la crea y
        # protege junto con su carpeta superior. El nombre de tarea contiene caracteres que Windows no admite, de modo que el
        # guardado falla siempre: nunca existe una tarea SYSTEM sin bandeja de reserva aislada.
        $defProgramData = Join-Path $secureRoot "DefaultOutboxProgramData"
        Set-ProtectedAdminDirectory -Path $defProgramData
        $defParent = Join-Path $defProgramData "GymSystem"
        $defOutbox = Join-Path $defParent "BackupAlerts"
        $defReg = Invoke-DrillRegistration -TaskName "GymDrillDef_${runId}_<?>" -UseDefaultFallback -ProgramDataOverride $defProgramData -Arguments @("-BackupDirectory", (Join-Path $tempRoot "def_bk"), "-LogDirectory", (Join-Path $tempRoot "def_log"),
            "-InstallDirectory", (Join-Path $secureRoot "def_inst"), "-NoSqlServiceAccount", "-SqlcmdPath", $a7SafeSqlcmd)
        $defTasks = @(Get-DrillTasks -NamePattern "GymDrillDef_*")
        Remove-DrillTasks -NamePattern "GymDrillDef_*"
        $defProtected = @(@($defParent, $defOutbox) | Where-Object { (Test-Path -LiteralPath $_ -PathType Container) -and (Get-Acl -LiteralPath $_).AreAccessRulesProtected -and
            (Get-Acl -LiteralPath $_).GetOwner([System.Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-32-544' }).Count -eq 2
        Assert-Check "Register-BackupTask creates and protects the default fallback outbox and its parent" `
            ($defProtected -and $defReg.Text.Contains("TASK_ALERT_OUTBOX_PROTECTED=$defOutbox")) "protegidas=$defProtected out=$($defReg.Text)"
        Assert-Check "Registration with a name Windows cannot store fails and leaves no task" ($defReg.ExitCode -ne 0 -and $defReg.Text -notmatch 'TASK_REGISTERED=' -and $defTasks.Count -eq 0) "exit=$($defReg.ExitCode), tareas=$($defTasks.Count)"

        # A7c5. Si falla la eliminacion de una tarea, la limpieza intenta igualmente las demas. Tareas inocuas: deshabilitadas,
        # sin desencadenador y sin los scripts de respaldo.
        $rmPattern = "GymDrillRm?_$runId"
        foreach ($n in 1..3) {
            $null = Register-ScheduledTask -TaskName "GymDrillRm${n}_$runId" -TaskPath $drillTaskPath -Action (New-ScheduledTaskAction -Execute "$tempRoot\inexistente.exe") `
                -Settings (New-ScheduledTaskSettingsSet -Disable) -ErrorAction Stop
        }
        $rmBefore = @(Get-DrillTasks -NamePattern $rmPattern).Count
        $rm = & {
            # Sustituye al cmdlet solo en este bloque: falla con la primera tarea que se intenta y elimina el resto
            $attempts = New-Object System.Collections.Generic.List[string]
            function Unregister-ScheduledTask {
                [CmdletBinding()]
                param([string]$TaskName, [string]$TaskPath, [switch]$Confirm)
                $attempts.Add($TaskName)
                if ($attempts.Count -eq 1) { throw "fallo sintetico" }
                ScheduledTasks\Unregister-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Confirm:$false -ErrorAction Stop
            }
            $message = ""
            try { Remove-DrillTasks -NamePattern $rmPattern } catch { $message = $_.Exception.Message }
            [PSCustomObject]@{ Attempts = $attempts.ToArray(); Message = $message }
        }
        $rmLeft = @(Get-DrillTasks -NamePattern $rmPattern | ForEach-Object { $_.TaskName })
        Remove-DrillTasks -NamePattern $rmPattern
        Assert-Check "Task cleanup keeps going after one task fails to unregister and reports the failure" `
            ($rmBefore -eq 3 -and $rm.Attempts.Count -eq 3 -and $rmLeft.Count -eq 1 -and $rmLeft[0] -eq $rm.Attempts[0] -and $rm.Message.Contains("$($rm.Attempts[0]): fallo sintetico")) `
            "antes=$rmBefore, intentos=[$($rm.Attempts -join ', ')], restantes=[$($rmLeft -join ', ')], error=$($rm.Message)"

        # A7d. OutboxDirectory invalido en un JSON valido: el notificador entrega igual en la reserva (exit 3) y el registro lo rechaza
        foreach ($badOb in @('C:\bandeja|<invalida>', 'relativa\bandeja')) {
            $markerBadPath = "MARCA_RUTA_INVALIDA_" + [Guid]::NewGuid().ToString("N")
            $badPathCfg = Join-Path $secureRoot ("alert-config-badpath-" + [Guid]::NewGuid().ToString("N").Substring(0, 6) + ".json")
            Write-AlertConfig -Path $badPathCfg -Outbox $badOb
            $bp = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] $markerBadPath", "-Message", "fallo sintetico $markerBadPath", "-ConfigPath", $badPathCfg)
            $bpFiles = @(Get-ChildItem -LiteralPath $defaultOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match $markerBadPath })
            $bpText = if ($bpFiles.Count -gt 0) { Get-Content -LiteralPath $bpFiles[0].FullName -Raw } else { "" }
            Assert-Check "Send-BackupAlert with invalid OutboxDirectory '$badOb' still delivers to the protected fallback outbox (exit 3)" `
                (($bp.ExitCode -eq 3) -and ($bpFiles.Count -eq 1) -and ($bpText -match 'CONFIG_ALERTA=ERROR: OutboxDirectory invalido') -and ($bp.Text -match 'BACKUP_ALERT_CONFIG=INVALID')) `
                "exit=$($bp.ExitCode), archivos=$($bpFiles.Count) out=$($bp.Text)"
            foreach ($f in $bpFiles) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
            $bpr = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $whatIfDir, "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\",
                "-AlertConfigPath", $badPathCfg, "-WhatIf")
            Assert-Check "Register-BackupTask rejects invalid OutboxDirectory '$badOb' (RUTA_INVALIDA)" (($bpr.ExitCode -ne 0) -and ($bpr.Text -match 'RUTA_INVALIDA')) "exit=$($bpr.ExitCode) out=$($bpr.Text)"
        }

        # A7e. Cuenta de tarea sin '$' (S4U): el registro fija -TaskAccount y Backup-Database lo entrega al notificador.
        # Limitacion documentada: el usuario de prueba esta deshabilitado y Backup-Database corre aqui con el token elevado
        # del administrador del simulacro (no con un token S4U real); la escritura real bajo la cuenta S4U/gMSA se verifica en el piloto.
        if ($stdUserName) {
            $s4uPlan = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $whatIfDir, "-TaskName", $whatIfTaskName, "-TaskPath", "\GymSystemCI\",
                "-RunAsAccount", $stdUserName, "-WhatIf")
            $s4uArgs = ($s4uPlan.Lines | Where-Object { $_ -match '^TASK_PLAN_ARGUMENTS=' } | Select-Object -First 1)
            $sysArgs = ($wi.Lines | Where-Object { $_ -match '^TASK_PLAN_ARGUMENTS=' } | Select-Object -First 1)
            Assert-Check "Register-BackupTask passes -TaskAccount <SID> for a non-SYSTEM (S4U) account and not for SYSTEM" `
                (($s4uPlan.ExitCode -eq 0) -and ($null -ne $s4uArgs) -and ($s4uArgs -match [regex]::Escape("-TaskAccount `"$stdUserSid`"")) -and ($null -ne $sysArgs) -and ($sysArgs -notmatch '-TaskAccount')) `
                "exit=$($s4uPlan.ExitCode) args=$s4uArgs"

            $s4uOutbox = Join-Path $secureRoot "s4u_outbox"
            Set-ProtectedAdminDirectory -Path $s4uOutbox
            Grant-TestAce -Path $s4uOutbox -Sid $stdUserSid -Rights Modify -Inherit
            $s4uCfg = Join-Path $secureRoot "alert-config-s4u.json"
            Write-AlertConfig -Path $s4uCfg -Outbox $s4uOutbox
            $s4uDir = Join-Path $tempRoot "s4u_backups"
            New-Item -ItemType Directory -Path $s4uDir -Force | Out-Null
            $s4uOld = New-OldBak -Dir $s4uDir -Name "SistemaGimnasio_Full_20250101_000000_s4u00001.bak" -AgeDays 30
            $s4uLegacy = Invoke-PsFile -ScriptPath $backupPs1 -Arguments @("-BackupDirectory", $s4uDir, "-SqlcmdPath", "C:\inexistente\sqlcmd.exe",
                "-AlertScriptPath", $alertPs1, "-AlertConfigPath", $s4uCfg)
            $legacyFiles = @(Get-ChildItem -LiteralPath $s4uOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
            $s4uRun = Invoke-PsFile -ScriptPath $backupPs1 -Arguments @("-BackupDirectory", $s4uDir, "-SqlcmdPath", "C:\inexistente\sqlcmd.exe",
                "-AlertScriptPath", $alertPs1, "-AlertConfigPath", $s4uCfg, "-TaskAccount", $stdUserSid)
            $s4uFiles = @(Get-ChildItem -LiteralPath $s4uOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
            Assert-Check "Backup-Database forwards -TaskAccount so the outbox granted to a non-'$' task account is used (without it, it is rejected)" `
                (($s4uLegacy.ExitCode -ne 0) -and ($legacyFiles.Count -eq 0) -and ($s4uRun.ExitCode -ne 0) -and ($s4uFiles.Count -eq 1) -and (Test-Path -LiteralPath $s4uOld) -and
                 ($s4uRun.Text -notmatch 'script de alerta .+ termin')) `
                "sinTaskAccount=$($legacyFiles.Count), conTaskAccount=$($s4uFiles.Count), copiaPrevia=$(Test-Path -LiteralPath $s4uOld) out=$($s4uRun.Text)"
            $legacyFb = @(Get-ChildItem -LiteralPath $defaultOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match 's4u_backups' })
            foreach ($f in $legacyFb) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }

            # -TaskAccount ilegible: no suprime la alerta (reserva, exit 3)
            $markerBadAcct = "MARCA_CUENTA_" + [Guid]::NewGuid().ToString("N")
            $ba = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] $markerBadAcct", "-Message", "fallo sintetico $markerBadAcct", "-ConfigPath", $failCfg, "-TaskAccount", "S-1-5-32-545")
            $baFiles = @(Get-ChildItem -LiteralPath $failOutbox, $defaultOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match $markerBadAcct })
            Assert-Check "Send-BackupAlert with a broad -TaskAccount still delivers the alert and reports it (exit 3)" `
                (($ba.ExitCode -eq 3) -and ($baFiles.Count -eq 1) -and ($ba.Text -match 'BACKUP_ALERT_TASK_ACCOUNT=INVALID')) "exit=$($ba.ExitCode), archivos=$($baFiles.Count)"
        }
    }

    # A6j. Inspeccion directa del SmtpClient configurado: limpia machine.config y exige EnableSsl ante cualquier credencial efectiva
    $parseErrors = $null
    $alertAst = [System.Management.Automation.Language.Parser]::ParseFile($alertPs1, [ref]$null, [ref]$parseErrors)
    $smtpFnAst = $alertAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'New-BackupAlertSmtpClient' }, $true)
    $smtpInspectOk = $false
    $smtpInspectDiag = "funcion New-BackupAlertSmtpClient no encontrada"
    if ($null -ne $smtpFnAst) {
        Invoke-Expression $smtpFnAst.Extent.Text
        # 1) Pre-cargar credenciales simulando machine.config, sin SmtpAuthFile -> deben limpiarse
        $seeded = New-Object System.Net.Mail.SmtpClient
        $seeded.set_UseDefaultCredentials($true)
        $seeded.set_Credentials((New-Object System.Net.NetworkCredential("machine_user_example", "dummy_example_val")))
        $cfgNoAuth = [PSCustomObject]@{ Server = "127.0.0.1"; Port = 2599; UseSsl = $false; SmtpAuthFile = "" }
        $c1 = New-BackupAlertSmtpClient -SmtpConfig $cfgNoAuth -Client $seeded
        $c1Ok = ($c1.UseDefaultCredentials -eq $false) -and ($null -eq $c1.Credentials) -and ($c1.EnableSsl -eq $false) -and ($c1.Host -eq "127.0.0.1")
        $c1.Dispose()

        # 2) Con SmtpAuthFile real y UseSsl=true -> carga credencial y mantiene UseDefaultCredentials=false + EnableSsl=true
        $clixmlPath = Join-Path $secureRoot "smtp-auth-inspect.clixml"
        $sampleAuth = New-Object System.Management.Automation.PSCredential("alert_user_example", (ConvertTo-SecureString "dummy_example_val" -AsPlainText -Force))
        $sampleAuth | Export-Clixml -LiteralPath $clixmlPath
        $cfgWithAuth = [PSCustomObject]@{ Server = "127.0.0.1"; Port = 587; UseSsl = $true; SmtpAuthFile = $clixmlPath }
        $c2 = New-BackupAlertSmtpClient -SmtpConfig $cfgWithAuth
        $c2Ok = ($c2.UseDefaultCredentials -eq $false) -and ($null -ne $c2.Credentials) -and ($c2.EnableSsl -eq $true)
        $c2.Dispose()

        # 3) Con SmtpAuthFile real y UseSsl=false -> rechazado con SMTP_REJECTED
        $c3Rejected = $false
        try {
            $cfgNoSslAuth = [PSCustomObject]@{ Server = "127.0.0.1"; Port = 587; UseSsl = $false; SmtpAuthFile = $clixmlPath }
            $c3 = New-BackupAlertSmtpClient -SmtpConfig $cfgNoSslAuth
            if ($c3) { $c3.Dispose() }
        } catch {
            $c3Rejected = ($_.Exception.Message -match '^SMTP_REJECTED:')
        }

        $smtpInspectOk = $c1Ok -and $c2Ok -and $c3Rejected
        $smtpInspectDiag = "clearMachineConfig=$c1Ok, tlsWithAuth=$c2Ok, rejectNoTls=$c3Rejected"
    }
    Assert-Check "Configured SmtpClient clears inherited machine.config credentials and enforces EnableSsl for effective auth" $smtpInspectOk $smtpInspectDiag

    # A6k. Comportamiento alineado cuando falta el JSON de alerta (implicito ausente -> exit 0 local-only; explicito ausente -> exit 3 CONFIG_ALERTA=ERROR)
    $markerNoCfg = "MARCA_NOCFG_" + [Guid]::NewGuid().ToString("N")
    $nc = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] $markerNoCfg", "-Message", "fallo sintetico")
    $ncFiles = @(Get-ChildItem -LiteralPath $defaultOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match $markerNoCfg })
    $ncText = if ($ncFiles.Count -gt 0) { Get-Content -LiteralPath $ncFiles[0].FullName -Raw } else { "" }
    Assert-Check "Missing optional implicit alert JSON delivers locally without error (exit 0, NOT_CONFIGURED)" `
        ($nc.ExitCode -eq 0 -and $nc.Text -match 'BACKUP_ALERT_MAIL=NOT_CONFIGURED' -and $ncFiles.Count -eq 1 -and $ncText -notmatch 'CONFIG_ALERTA=ERROR') `
        "exit=$($nc.ExitCode), alertas=$($ncFiles.Count)"
    foreach ($f in $ncFiles) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }

    $missingExplicitCfg = Join-Path $secureRoot "alert-config-missing-does-not-exist.json"
    $markerMiss = "MARCA_MISSING_" + [Guid]::NewGuid().ToString("N")
    $mc = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] $markerMiss", "-Message", "fallo sintetico", "-ConfigPath", $missingExplicitCfg)
    $mcFiles = @(Get-ChildItem -LiteralPath $defaultOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match $markerMiss })
    $mcText = if ($mcFiles.Count -gt 0) { Get-Content -LiteralPath $mcFiles[0].FullName -Raw } else { "" }
    Assert-Check "Missing explicit -ConfigPath delivers to protected fallback outbox and reports CONFIG_ALERTA=ERROR (exit 3)" `
        ($mc.ExitCode -eq 3 -and $mc.Text -match 'BACKUP_ALERT_CONFIG=MISSING' -and $mcFiles.Count -eq 1 -and $mcText -match 'CONFIG_ALERTA=ERROR') `
        "exit=$($mc.ExitCode), alertas=$($mcFiles.Count)"
    foreach ($f in $mcFiles) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }

    # A6l. Bandeja de reserva explicita: sustituye a la del equipo y nunca cae a ella, ni siquiera si es invalida
    $ownFallback = Join-Path $secureRoot "explicit_fallback_outbox"
    $before = @(Get-ChildItem -LiteralPath $defaultOutbox -Force).Count
    $ef = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] reserva explicita", "-Message", "fallo sintetico", "-ConfigPath", $missingExplicitCfg, "-FallbackOutboxDirectory", $ownFallback)
    $efFiles = @(Get-ChildItem -LiteralPath $ownFallback -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
    Assert-Check "Send-BackupAlert -FallbackOutboxDirectory replaces the machine fallback outbox (exit 3)" `
        ($ef.ExitCode -eq 3 -and $efFiles.Count -eq 1 -and @(Get-ChildItem -LiteralPath $defaultOutbox -Force).Count -eq $before) "exit=$($ef.ExitCode), explicita=$($efFiles.Count) out=$($ef.Text)"
    $ei = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] reserva invalida", "-Message", "fallo sintetico", "-ConfigPath", $missingExplicitCfg, "-FallbackOutboxDirectory", "relativa\reserva")
    Assert-Check "Send-BackupAlert with an invalid -FallbackOutboxDirectory fails closed (exit 4) instead of using the machine outbox" `
        ($ei.ExitCode -eq 4 -and $ei.Text -match 'FallbackOutboxDirectory invalido' -and @(Get-ChildItem -LiteralPath $defaultOutbox -Force).Count -eq $before) "exit=$($ei.ExitCode) out=$($ei.Text)"

    # A6m. Un notificador que no admite la reserva explicita no se invoca cuando esta se exige (usaria la del equipo)
    $legacyAlert = Join-Path $secureRoot "legacy-alert.ps1"
    Set-Content -LiteralPath $legacyAlert -Encoding ASCII -Value 'param($Subject, $Message, $ServerInstance, $DatabaseName, $TimestampUtc) Set-Content -LiteralPath (Join-Path $PSScriptRoot "legacy-alert-invoked.txt") -Value $Subject'
    $legacyMarker = Join-Path $secureRoot "legacy-alert-invoked.txt"
    $legacyArgs = @("-BackupDirectory", $failDir, "-SqlcmdPath", "C:\inexistente\sqlcmd.exe", "-AlertScriptPath", $legacyAlert)
    $la1 = Invoke-PsFile -ScriptPath $backupPs1 -Arguments ($legacyArgs + @("-AlertFallbackOutboxDirectory", $ownFallback))
    $laSkipped = -not (Test-Path -LiteralPath $legacyMarker)
    $la2 = Invoke-PsFile -ScriptPath $backupPs1 -Arguments $legacyArgs
    Assert-Check "Backup-Database skips a notifier without -FallbackOutboxDirectory only when an explicit fallback is required" `
        ($la1.ExitCode -ne 0 -and $laSkipped -and $la2.ExitCode -ne 0 -and (Test-Path -LiteralPath $legacyMarker)) "conReserva: omitido=$laSkipped; sinReserva: invocado=$(Test-Path -LiteralPath $legacyMarker)"

    # A6n. Register-BackupTask valida la bandeja de reserva explicita con las mismas reglas que las demas rutas
    foreach ($case in @(
        @{ Name = "relative path"; Fallback = "relativa\reserva"; Extra = @(); Expect = 'RUTA_INVALIDA' },
        @{ Name = "path inside BackupDirectory"; Fallback = (Join-Path $whatIfDir "reserva"); Extra = @(); Expect = 'RUTA_SOLAPADA: -BackupDirectory' },
        @{ Name = "notifier without support"; Fallback = $ownFallback; Extra = @("-AlertScriptPath", $legacyAlert); Expect = 'ALERT_SCRIPT_NO_SOPORTA_FALLBACK' })) {
        $rf = Invoke-PsFile -ScriptPath $registerPs1 -Arguments (@("-BackupDirectory", $whatIfDir, "-TaskName", $whatIfTaskName, "-TaskPath", $drillTaskPath,
            "-AlertFallbackOutboxDirectory", $case.Fallback, "-WhatIf") + $case.Extra)
        Assert-Check "Register-BackupTask rejects -AlertFallbackOutboxDirectory: $($case.Name)" ($rf.ExitCode -ne 0 -and $rf.Text -match $case.Expect) "exit=$($rf.ExitCode) out=$($rf.Text)"
    }

    # =========================================================
    # Fase B: en vivo con LocalDB
    # =========================================================
    $sqlcmdExe = Find-Sqlcmd
    $sqllocaldb = Find-SqlLocalDb
    $liveAvailable = ($null -ne $sqlcmdExe) -and ($null -ne $sqllocaldb)
    if ($RequireLive) {
        Assert-Check "Live tooling available (sqlcmd + SqlLocalDB)" $liveAvailable "sqlcmd='$sqlcmdExe', sqllocaldb='$sqllocaldb'"
        Assert-Check "Running elevated (required to register the scheduled task)" $isAdmin "admin=$isAdmin"
    }

    if ($liveAvailable) {
        $metrics.liveExecuted = $true
        Write-Host "`n--- B1: Instancias LocalDB privadas y datos sinteticos ---" -ForegroundColor Yellow
        $origName = "GymOrig$runId"
        $destName = "GymDest$runId"
        foreach ($inst in @($origName, $destName)) {
            $c = Invoke-Native -Exe $sqllocaldb -Arguments @("create", $inst, "-s")
            if ($c.ExitCode -eq 0) { $instancesCreated.Add($inst) }
            Assert-Check "LocalDB instance $inst created and started" ($c.ExitCode -eq 0) $c.Text
        }
        $origInst = "(localdb)\$origName"
        $destInst = "(localdb)\$destName"
        $metrics.sourceInstance = $origInst
        $metrics.destinationInstance = $destInst

        $schema = Invoke-Native -Exe $sqlcmdExe -Arguments @("-S", $origInst, "-E", "-b", "-i", $schemaSql)
        Assert-Check "Schema database/SistemaGimnasio.sql applied on source instance" ($schema.ExitCode -eq 0) "exit=$($schema.ExitCode) $($schema.Text)"

        $seedSql = @'
SET NOCOUNT ON;
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion)
VALUES (N'Plan Sintetico Mensual', 30, 500.00, N'Dias'),
       (N'Plan Sintetico Trimestral', 90, 1350.00, N'Dias'),
       (N'Plan Sintetico Anual', 12, 4800.00, N'Meses');
-- Migracion 005: todo pago nuevo exige MedioPago y operador (CK_Pagos_Comprobante_Obligatorio)
INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal)
VALUES (N'recep.sintetica', N'Recepcion Sintetica', N'recepcion', N'HASH_SINTETICO', N'SAL_SINTETICA');
;WITH n AS (SELECT TOP (__MEMBERS__) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i FROM sys.all_objects a CROSS JOIN sys.all_objects b)
INSERT INTO dbo.Miembros (nombre, telefono, direccion, edad, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia, huella)
SELECT CONCAT(N'Socio Sintetico ', i), CONCAT(N'555', RIGHT(CONCAT(N'0000000', i), 7)), N'Domicilio sintetico', 18 + (i % 50), N'Activo',
       DATEADD(DAY, -(i % 365), '2026-11-30'), DATEADD(DAY, -(i % 30), '2026-11-30'), DATEADD(DAY, 30 - (i % 30), '2026-11-30'), (i % 3) + 1, NULL
FROM n;
;WITH n AS (SELECT TOP (__PAYMENTS__) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i FROM sys.all_objects a CROSS JOIN sys.all_objects b)
INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico)
SELECT (i % 3) + 1, (i % __MEMBERS__) + 1, DATEADD(MINUTE, -7 * i, '2026-11-30T21:00:00'), CASE i % 3 WHEN 0 THEN 500.00 WHEN 1 THEN 1350.00 ELSE 4800.00 END,
       CASE i % 3 WHEN 0 THEN N'Efectivo' WHEN 1 THEN N'Tarjeta' ELSE N'Transferencia' END,
       (SELECT id FROM dbo.Operadores WHERE usuario = N'recep.sintetica'), N'recep.sintetica', N'Recepcion Sintetica'
FROM n;
;WITH n AS (SELECT TOP (__VISITS__) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i FROM sys.all_objects a CROSS JOIN sys.all_objects b)
INSERT INTO dbo.Visitas (nombre, fecha, precio)
SELECT CONCAT(N'Visitante Sintetico ', i), DATEADD(MINUTE, -11 * i, '2026-11-30T21:00:00'), 80.00
FROM n;
DECLARE @OpId BIGINT = (SELECT id FROM dbo.Operadores WHERE usuario = N'recep.sintetica');
-- Migraciones 016 y 017: catalogo, referencias emitidas, ventas, detalle, cancelaciones y anulaciones sinteticas
INSERT INTO dbo.CategoriasProducto (Nombre)
VALUES (N'Bebidas Sinteticas'),
       (N'Suplementos Sinteticos'),
       (N'Accesorios Sinteticos');
INSERT INTO dbo.Productos (CategoriaId, Nombre, Precio)
SELECT c.id, v.Nombre, v.Precio
FROM (VALUES
    (N'Bebidas Sinteticas',     N'Agua Sintetica 1L',          20.00),
    (N'Bebidas Sinteticas',     N'Electrolito Sintetico',      35.00),
    (N'Suplementos Sinteticos', N'Proteina Sintetica Scoop',   55.00),
    (N'Suplementos Sinteticos', N'Barra Energetica Sintetica', 40.00),
    (N'Accesorios Sinteticos',  N'Toalla Sintetica',          120.00),
    (N'Accesorios Sinteticos',  N'Candado Sintetico',          95.00)
) AS v(Categoria, Nombre, Precio)
INNER JOIN dbo.CategoriasProducto AS c ON c.Nombre = v.Categoria;
;WITH n AS (SELECT TOP (__SALES__) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i FROM sys.all_objects a CROSS JOIN sys.all_objects b),
p AS (SELECT id, Nombre, Precio, ROW_NUMBER() OVER (ORDER BY id) AS rn FROM dbo.Productos)
INSERT INTO dbo.VentasReferenciasEmitidas (ReferenciaOperacion, OperadorId, OperadorUsuario, PuestoId, Puesto, MedioPago, Renglones, ContenidoHash)
SELECT CONCAT(N'REF-DRILL-VTA-', RIGHT(CONCAT(N'000000', n.i), 6)),
       @OpId,
       N'recep.sintetica',
       CAST('11111111-1111-1111-1111-111111111111' AS UNIQUEIDENTIFIER),
       N'PUESTO-DRILL',
       CASE n.i % 3 WHEN 0 THEN N'Efectivo' WHEN 1 THEN N'Tarjeta' ELSE N'Transferencia' END,
       CAST(CONCAT(N'<r n="1" p="', p.id, N'" c="', ((n.i - 1) % 3) + 1, N'" precio="', CAST(p.Precio AS NVARCHAR(20)), N'"/>') AS XML),
       CAST(HASHBYTES('SHA2_256', CONCAT(N'DRILL-VTA-', n.i)) AS BINARY(32))
FROM n
INNER JOIN p ON p.rn = ((n.i - 1) % 6) + 1;
;WITH n AS (SELECT TOP (__SALES__) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i FROM sys.all_objects a CROSS JOIN sys.all_objects b),
p AS (SELECT id, Precio, ROW_NUMBER() OVER (ORDER BY id) AS rn FROM dbo.Productos)
INSERT INTO dbo.Ventas (FechaHora, Total, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico, ReferenciaOperacion)
SELECT DATEADD(MINUTE, -9 * n.i, '2026-11-30T21:00:00'),
       CAST(p.Precio * (((n.i - 1) % 3) + 1) AS DECIMAL(10,2)),
       CASE n.i % 3 WHEN 0 THEN N'Efectivo' WHEN 1 THEN N'Tarjeta' ELSE N'Transferencia' END,
       @OpId,
       N'recep.sintetica',
       N'Recepcion Sintetica',
       CONCAT(N'REF-DRILL-VTA-', RIGHT(CONCAT(N'000000', n.i), 6))
FROM n
INNER JOIN p ON p.rn = ((n.i - 1) % 6) + 1
ORDER BY n.i;
;WITH n AS (SELECT TOP (__SALES__) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i FROM sys.all_objects a CROSS JOIN sys.all_objects b),
p AS (SELECT pr.id, pr.Nombre, pr.Precio, c.Nombre AS Categoria, ROW_NUMBER() OVER (ORDER BY pr.id) AS rn
      FROM dbo.Productos AS pr INNER JOIN dbo.CategoriasProducto AS c ON c.id = pr.CategoriaId)
INSERT INTO dbo.VentasDetalle (VentaId, Renglon, ProductoId, NombreHistorico, CategoriaHistorica, PrecioUnitario, Cantidad, Importe)
SELECT v.id,
       1,
       p.id,
       p.Nombre,
       p.Categoria,
       p.Precio,
       ((n.i - 1) % 3) + 1,
       CAST(p.Precio * (((n.i - 1) % 3) + 1) AS DECIMAL(10,2))
FROM n
INNER JOIN dbo.Ventas AS v ON v.ReferenciaOperacion = CONCAT(N'REF-DRILL-VTA-', RIGHT(CONCAT(N'000000', n.i), 6))
INNER JOIN p ON p.rn = ((n.i - 1) % 6) + 1;
INSERT INTO dbo.VentasCanceladas (VentaId, Motivo, FechaHora, OperadorId, OperadorUsuario, OperadorNombreHistorico)
SELECT TOP (__CANCELLED_SALES__) v.id,
       N'Cancelacion sintetica de simulacro',
       DATEADD(MINUTE, 5, v.FechaHora),
       @OpId,
       N'recep.sintetica',
       N'Recepcion Sintetica'
FROM dbo.Ventas AS v
ORDER BY v.id;
INSERT INTO dbo.VentasReferenciasAnuladas (ReferenciaOperacion, OperadorId, OperadorUsuario)
VALUES (N'REF-DRILL-ANUL-000001', @OpId, N'recep.sintetica'),
       (N'REF-DRILL-ANUL-000002', @OpId, N'recep.sintetica');
'@
        $seedSql = $seedSql.Replace("__MEMBERS__", [string]$SyntheticMembers).Replace("__PAYMENTS__", [string]$SyntheticPayments).Replace("__VISITS__", [string]$SyntheticVisits).Replace("__SALES__", [string]$SyntheticSales).Replace("__CANCELLED_SALES__", [string]$SyntheticCancelledSales)
        $seedFile = Join-Path $tempRoot "seed.sql"
        Set-Content -LiteralPath $seedFile -Value $seedSql -Encoding UTF8
        $seed = Invoke-Native -Exe $sqlcmdExe -Arguments @("-S", $origInst, "-E", "-b", "-I", "-d", "SistemaGimnasio", "-i", $seedFile)
        Assert-Check "Synthetic data loaded on source instance" ($seed.ExitCode -eq 0) "exit=$($seed.ExitCode) $($seed.Text)"

        $fpSql = @'
SET NOCOUNT ON;
CREATE TABLE #fp (t NVARCHAR(300) NOT NULL, c BIGINT NOT NULL, k BIGINT NOT NULL);
DECLARE @sql NVARCHAR(MAX) = N'';
SELECT @sql = @sql + N'INSERT INTO #fp SELECT N''' + s.name + N'.' + t.name + N''', COUNT_BIG(*), ISNULL(CHECKSUM_AGG(BINARY_CHECKSUM(*)), 0) FROM ' + QUOTENAME(s.name) + N'.' + QUOTENAME(t.name) + N'; '
FROM sys.tables AS t INNER JOIN sys.schemas AS s ON s.schema_id = t.schema_id WHERE t.is_ms_shipped = 0;
EXEC sys.sp_executesql @sql;
INSERT INTO #fp SELECT N'agg.SumaPagos', COUNT_BIG(*), CAST(ISNULL(SUM(Monto), 0) * 100 AS BIGINT) FROM dbo.Pagos;
INSERT INTO #fp SELECT N'agg.SumaVentas', COUNT_BIG(*), CAST(ISNULL(SUM(Total), 0) * 100 AS BIGINT) FROM dbo.Ventas;
INSERT INTO #fp SELECT N'agg.SumaVentasCanceladas', COUNT_BIG(*), CAST(ISNULL(SUM(v.Total), 0) * 100 AS BIGINT) FROM dbo.VentasCanceladas AS vc INNER JOIN dbo.Ventas AS v ON v.id = vc.VentaId;
SELECT CONCAT(t, N'|', c, N'|', k) FROM #fp ORDER BY t;
'@
        $fpFile = Join-Path $tempRoot "fingerprint.sql"
        Set-Content -LiteralPath $fpFile -Value $fpSql -Encoding UTF8

        function Get-Fingerprint {
            param([string]$Instance, [string]$Database)
            $r = Invoke-Native -Exe $sqlcmdExe -Arguments @("-S", $Instance, "-E", "-b", "-d", $Database, "-h", "-1", "-W", "-i", $fpFile)
            $map = [ordered]@{}
            foreach ($l in $r.Lines) {
                if ($l -match '^([^|]+)\|(\d+)\|(-?\d+)$') { $map[$Matches[1]] = [PSCustomObject]@{ Count = [long]$Matches[2]; Checksum = [long]$Matches[3] } }
            }
            return [PSCustomObject]@{ ExitCode = $r.ExitCode; Map = $map; Text = $r.Text }
        }

        $fpBefore = Get-Fingerprint -Instance $origInst -Database "SistemaGimnasio"
        $recoveryPointUtc = (Get-Date).ToUniversalTime()
        $pagosBefore = if ($fpBefore.Map.Contains('dbo.Pagos')) { $fpBefore.Map['dbo.Pagos'].Count } else { -1 }
        $catBefore = if ($fpBefore.Map.Contains('dbo.CategoriasProducto')) { $fpBefore.Map['dbo.CategoriasProducto'].Count } else { -1 }
        $prodBefore = if ($fpBefore.Map.Contains('dbo.Productos')) { $fpBefore.Map['dbo.Productos'].Count } else { -1 }
        $ventasBefore = if ($fpBefore.Map.Contains('dbo.Ventas')) { $fpBefore.Map['dbo.Ventas'].Count } else { -1 }
        $detBefore = if ($fpBefore.Map.Contains('dbo.VentasDetalle')) { $fpBefore.Map['dbo.VentasDetalle'].Count } else { -1 }
        $cancBefore = if ($fpBefore.Map.Contains('dbo.VentasCanceladas')) { $fpBefore.Map['dbo.VentasCanceladas'].Count } else { -1 }
        $anulBefore = if ($fpBefore.Map.Contains('dbo.VentasReferenciasAnuladas')) { $fpBefore.Map['dbo.VentasReferenciasAnuladas'].Count } else { -1 }
        $emitBefore = if ($fpBefore.Map.Contains('dbo.VentasReferenciasEmitidas')) { $fpBefore.Map['dbo.VentasReferenciasEmitidas'].Count } else { -1 }
        $sumaVentasBefore = if ($fpBefore.Map.Contains('agg.SumaVentas')) { $fpBefore.Map['agg.SumaVentas'].Checksum } else { -1 }
        $sumaCancBefore = if ($fpBefore.Map.Contains('agg.SumaVentasCanceladas')) { $fpBefore.Map['agg.SumaVentasCanceladas'].Checksum } else { -1 }
        Assert-Check "Source fingerprint captured (all user tables)" ($fpBefore.ExitCode -eq 0 -and $fpBefore.Map.Count -ge 5 -and $pagosBefore -eq $SyntheticPayments) "tablas=$($fpBefore.Map.Count), pagos=$pagosBefore"
        Assert-Check "Source fingerprint includes synthetic catalog and product sales" `
            ($catBefore -eq 3 -and $prodBefore -eq 6 -and $ventasBefore -eq $SyntheticSales -and $detBefore -eq $SyntheticSales -and $cancBefore -eq $SyntheticCancelledSales -and $anulBefore -eq 2 -and $emitBefore -eq $SyntheticSales -and $sumaVentasBefore -gt 0 -and $sumaCancBefore -gt 0) `
            "categorias=$catBefore, productos=$prodBefore, ventas=$ventasBefore, renglones=$detBefore, canceladas=$cancBefore, anuladas=$anulBefore, emitidas=$emitBefore, sumaCentavos=$sumaVentasBefore, canceladoCentavos=$sumaCancBefore"

        # ---------------- B2: respaldo real ----------------
        Write-Host "`n--- B2: Respaldo real con Backup-Database.ps1 ---" -ForegroundColor Yellow
        $bkDir = Join-Path $tempRoot "backups"
        New-Item -ItemType Directory -Path $bkDir -Force | Out-Null
        $aclLive = Invoke-PsFile -ScriptPath $aclPs1 -Arguments @("-Path", $bkDir, "-ServiceAccount", $currentSid)
        Assert-Check "Backup destination restricted to SYSTEM/Administrators/service account" ($aclLive.ExitCode -eq 0 -and $aclLive.Text -match 'ACL_RESTRICTED=OK') "exit=$($aclLive.ExitCode)"
        $oldExpired = New-OldBak -Dir $bkDir -Name "SistemaGimnasio_Full_20250101_000000_old00001.bak" -AgeDays 30
        $oldRecent = New-OldBak -Dir $bkDir -Name "SistemaGimnasio_Full_20250102_000000_new00001.bak" -AgeDays 2
        $liveOutbox = Join-Path $secureRoot "live_outbox"
        $liveCfg = Join-Path $secureRoot "alert-config-live.json"
        Write-AlertConfig -Path $liveCfg -Outbox $liveOutbox
        $liveStatus = Join-Path $tempRoot "live_status.json"
        $liveLog = Join-Path $tempRoot "live_backup.log"
        $bkWatch = [System.Diagnostics.Stopwatch]::StartNew()
        $bk = Invoke-PsFile -ScriptPath $backupPs1 -Arguments @("-ServerInstance", $origInst, "-BackupDirectory", $bkDir, "-RetentionDays", "14",
            "-RequireRestrictedAcl", "-AllowedAclPrincipals", $currentSid, "-SqlcmdPath", $sqlcmdExe,
            "-StatusPath", $liveStatus, "-LogPath", $liveLog, "-AlertScriptPath", $alertPs1, "-AlertConfigPath", $liveCfg)
        $bkWatch.Stop()
        $metrics.backupSeconds = [math]::Round($bkWatch.Elapsed.TotalSeconds, 2)
        $ls = Read-StatusJson -Path $liveStatus
        $bakFile = if ($ls) { [string]$ls.backupFile } else { $null }
        $bkOk = ($bk.ExitCode -eq 0) -and ($bk.Text -match 'BACKUP_VERIFIED=OK') -and ($bk.Text -match '\[ACL OK\] Solo SYSTEM') -and ($null -ne $ls) -and ($ls.status -eq 'OK') -and $bakFile -and (Test-Path -LiteralPath $bakFile)
        Assert-Check "Verified backup created with sqlcmd -b, CHECKSUM and VERIFYONLY" $bkOk `
            $(if ($bkOk) { "Archivo $bakFile ($($ls.backupBytes) bytes) en $($metrics.backupSeconds) s" } else { "exit=$($bk.ExitCode) out=$($bk.Text)" })
        if ($ls) { $metrics.backupBytes = $ls.backupBytes }
        Assert-Check "Retention ran only after verified backup (expired removed, recent kept)" ((-not (Test-Path -LiteralPath $oldExpired)) -and (Test-Path -LiteralPath $oldRecent)) `
            "expiradaEliminada=$(-not (Test-Path -LiteralPath $oldExpired)), recienteConservada=$(Test-Path -LiteralPath $oldRecent)"
        Assert-Check "Successful backup raises no alert" (@(Get-ChildItem -LiteralPath $liveOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue).Count -eq 0) "sin alertas"

        # ---------------- B3: escrituras posteriores e incidente ----------------
        Write-Host "`n--- B3: Escrituras posteriores al respaldo (perdida simulada) ---" -ForegroundColor Yellow
        $lostSql = @'
SET NOCOUNT ON;
DECLARE @OpId BIGINT = (SELECT id FROM dbo.Operadores WHERE usuario = N'recep.sintetica');
INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, MedioPago, OperadorId, OperadorUsuario)
SELECT TOP (__LOST_PAYMENTS__) 1, 1, GETDATE(), 500.00, N'Efectivo', @OpId, N'recep.sintetica' FROM sys.all_objects;
INSERT INTO dbo.Visitas (nombre, fecha, precio)
SELECT TOP (__LOST_VISITS__) N'Visitante Posterior Sintetico', GETDATE(), 80.00 FROM sys.all_objects;
DECLARE @ProdId BIGINT, @ProdNombre NVARCHAR(100), @ProdCat NVARCHAR(60), @ProdPrecio DECIMAL(10,2);
SELECT TOP 1 @ProdId = pr.id, @ProdNombre = pr.Nombre, @ProdCat = c.Nombre, @ProdPrecio = pr.Precio
FROM dbo.Productos AS pr INNER JOIN dbo.CategoriasProducto AS c ON c.id = pr.CategoriaId ORDER BY pr.id;
;WITH n AS (SELECT TOP (__LOST_SALES__) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i FROM sys.all_objects)
INSERT INTO dbo.VentasReferenciasEmitidas (ReferenciaOperacion, OperadorId, OperadorUsuario, PuestoId, Puesto, MedioPago, Renglones, ContenidoHash)
SELECT CONCAT(N'REF-DRILL-LOST-', RIGHT(CONCAT(N'000000', i), 6)),
       @OpId,
       N'recep.sintetica',
       CAST('11111111-1111-1111-1111-111111111111' AS UNIQUEIDENTIFIER),
       N'PUESTO-DRILL',
       N'Efectivo',
       CAST(CONCAT(N'<r n="1" p="', @ProdId, N'" c="1" precio="', CAST(@ProdPrecio AS NVARCHAR(20)), N'"/>') AS XML),
       CAST(HASHBYTES('SHA2_256', CONCAT(N'DRILL-LOST-', i)) AS BINARY(32))
FROM n;
;WITH n AS (SELECT TOP (__LOST_SALES__) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i FROM sys.all_objects)
INSERT INTO dbo.Ventas (FechaHora, Total, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico, ReferenciaOperacion)
SELECT GETDATE(), @ProdPrecio, N'Efectivo', @OpId, N'recep.sintetica', N'Recepcion Sintetica', CONCAT(N'REF-DRILL-LOST-', RIGHT(CONCAT(N'000000', i), 6))
FROM n;
INSERT INTO dbo.VentasDetalle (VentaId, Renglon, ProductoId, NombreHistorico, CategoriaHistorica, PrecioUnitario, Cantidad, Importe)
SELECT v.id, 1, @ProdId, @ProdNombre, @ProdCat, @ProdPrecio, 1, @ProdPrecio
FROM dbo.Ventas AS v
WHERE v.ReferenciaOperacion LIKE N'REF-DRILL-LOST-%';
'@
        $lostSql = $lostSql.Replace("__LOST_PAYMENTS__", [string]$LostPayments).Replace("__LOST_VISITS__", [string]$LostVisits).Replace("__LOST_SALES__", [string]$LostSales)
        $lostFile = Join-Path $tempRoot "lost.sql"
        Set-Content -LiteralPath $lostFile -Value $lostSql -Encoding UTF8
        $lost = Invoke-Native -Exe $sqlcmdExe -Arguments @("-S", $origInst, "-E", "-b", "-I", "-d", "SistemaGimnasio", "-i", $lostFile)
        $fpAfterWrites = Get-Fingerprint -Instance $origInst -Database "SistemaGimnasio"
        $incidentUtc = (Get-Date).ToUniversalTime()
        Assert-Check "Post-backup synthetic writes committed on source" ($lost.ExitCode -eq 0 -and $fpAfterWrites.Map['dbo.Pagos'].Count -eq ($SyntheticPayments + $LostPayments) -and $fpAfterWrites.Map['dbo.Ventas'].Count -eq ($SyntheticSales + $LostSales)) "exit=$($lost.ExitCode) $($lost.Text)"

        # ---------------- B4: restauracion en otra instancia ----------------
        Write-Host "`n--- B4: Restauracion en instancia destino $destInst ---" -ForegroundColor Yellow
        $rtoWatch = [System.Diagnostics.Stopwatch]::StartNew()
        $rs = Invoke-Native -Exe $sqlcmdExe -Arguments @("-S", $destInst, "-E", "-b", "-v", "BackupFile=`"$bakFile`"", "-v", "ConfirmOverwriteExistingDrillDb=`"NO`"", "-i", $drillSql)
        $fpRestored = Get-Fingerprint -Instance $destInst -Database "SistemaGimnasio_Drill"
        $rsOk = ($rs.ExitCode -eq 0) -and ($rs.Text -match 'DRILL_STATUS=OK')
        Assert-Check "restore-drill.sql restored the backup on a different instance (VERIFYONLY + CHECKDB)" $rsOk `
            $(if ($rsOk) { "DRILL_STATUS=OK en $destInst" } else { "exit=$($rs.ExitCode) out=$($rs.Text)" })

        $expectedTotalVentas = ([decimal]$sumaVentasBefore / 100).ToString("0.00", [System.Globalization.CultureInfo]::InvariantCulture)
        $expectedTotalCanceladas = ([decimal]$sumaCancBefore / 100).ToString("0.00", [System.Globalization.CultureInfo]::InvariantCulture)
        $summarySalesOk = ($rs.Text -match ("Registros en CategoriasProducto:\s*" + $catBefore + "\b")) -and
                          ($rs.Text -match ("Registros en Productos:\s*" + $prodBefore + "\b")) -and
                          ($rs.Text -match ("Registros en Ventas:\s*" + $ventasBefore + "\s*\(Suma Total:\s*" + [regex]::Escape($expectedTotalVentas) + ",\s*Renglones:\s*" + $detBefore + ",\s*Intentos anulados:\s*" + $anulBefore + ",\s*Referencias emitidas:\s*" + $emitBefore + "\b")) -and
                          ($rs.Text -match ("Registros en VentasCanceladas:\s*" + $cancBefore + "\s*\(Suma Total cancelado:\s*" + [regex]::Escape($expectedTotalCanceladas) + "\b"))
        Assert-Check "restore-drill.sql summary reports categories, products, sales (with total) and cancelled sales" $summarySalesOk `
            $(if ($summarySalesOk) { "categorias=$catBefore, productos=$prodBefore, ventas=$ventasBefore (Total=$expectedTotalVentas), canceladas=$cancBefore (Total=$expectedTotalCanceladas)" } else { "Salida restore-drill no coincide con esperado (cat=$catBefore, prod=$prodBefore, ventas=$ventasBefore/$expectedTotalVentas, canc=$cancBefore/$expectedTotalCanceladas): $($rs.Text)" })

        $mismatch = @()
        foreach ($k in $fpBefore.Map.Keys) {
            $b = $fpBefore.Map[$k]
            $r = if ($fpRestored.Map.Contains($k)) { $fpRestored.Map[$k] } else { $null }
            if ($null -eq $r -or $r.Count -ne $b.Count -or $r.Checksum -ne $b.Checksum) { $mismatch += $k }
        }
        $rtoWatch.Stop()  # el RTO incluye restauracion, CHECKDB, huella y comparacion
        $metrics.tablesCompared = $fpBefore.Map.Count
        Assert-Check "Restored rows and checksums match the source at backup time (all tables)" ($fpRestored.ExitCode -eq 0 -and $mismatch.Count -eq 0 -and $fpRestored.Map.Count -eq $fpBefore.Map.Count) `
            "tablas=$($fpBefore.Map.Count), diferencias=[$($mismatch -join ', ')]"

        $lostPagos = $fpAfterWrites.Map['dbo.Pagos'].Count - $fpRestored.Map['dbo.Pagos'].Count
        $lostVis = $fpAfterWrites.Map['dbo.Visitas'].Count - $fpRestored.Map['dbo.Visitas'].Count
        $lostVentas = $fpAfterWrites.Map['dbo.Ventas'].Count - $fpRestored.Map['dbo.Ventas'].Count
        $metrics.lostRowsMeasured = $lostPagos + $lostVis + $lostVentas
        Assert-Check "Measured data loss equals writes after the backup" ($lostPagos -eq $LostPayments -and $lostVis -eq $LostVisits -and $lostVentas -eq $LostSales) "pagosPerdidos=$lostPagos, visitasPerdidas=$lostVis, ventasPerdidas=$lostVentas"

        $metrics.rtoSeconds = [math]::Round($rtoWatch.Elapsed.TotalSeconds, 2)
        $metrics.rpoSeconds = [math]::Round(($incidentUtc - $recoveryPointUtc).TotalSeconds, 2)
        Assert-Check "Measured RTO within target ($RtoTargetMinutes min)" ($metrics.rtoSeconds -le ($RtoTargetMinutes * 60)) "RTO medido=$($metrics.rtoSeconds) s"
        Assert-Check "Measured RPO within target ($RpoTargetHours h)" ($metrics.rpoSeconds -le ($RpoTargetHours * 3600)) "RPO medido=$($metrics.rpoSeconds) s ($($metrics.lostRowsMeasured) filas posteriores al respaldo)"
        Assert-Check "Theoretical worst-case RPO of the daily schedule within target (not measured)" ($metrics.rpoScheduleHours -le $RpoTargetHours) `
            "teorico: 24 h con respaldo diario; ~48 h si una corrida falla y nadie actua (la alerta 1001/bandeja permite intervenir antes)"

        # ---------------- B5: fallo SQL real con -b ----------------
        Write-Host "`n--- B5: Fallo SQL real (base inexistente en destino) ---" -ForegroundColor Yellow
        $sqlFailDir = Join-Path $tempRoot "sql_fail"
        New-Item -ItemType Directory -Path $sqlFailDir -Force | Out-Null
        $sqlFailOld = New-OldBak -Dir $sqlFailDir -Name "SistemaGimnasio_Full_20250101_000000_sqlf0001.bak" -AgeDays 30
        $sqlFailOutbox = Join-Path $secureRoot "sql_fail_outbox"
        $sqlFailCfg = Join-Path $secureRoot "alert-config-sqlfail.json"
        Write-AlertConfig -Path $sqlFailCfg -Outbox $sqlFailOutbox
        $sqlFailStatus = Join-Path $tempRoot "sql_fail_status.json"
        $sqlFailSince = (Get-Date).AddSeconds(-2)
        $sf = Invoke-PsFile -ScriptPath $backupPs1 -Arguments @("-ServerInstance", $destInst, "-BackupDirectory", $sqlFailDir, "-SqlcmdPath", $sqlcmdExe,
            "-StatusPath", $sqlFailStatus, "-AlertScriptPath", $alertPs1, "-AlertConfigPath", $sqlFailCfg)
        $sfs = Read-StatusJson -Path $sqlFailStatus
        $sfAlerts = @(Get-ChildItem -LiteralPath $sqlFailOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
        $sfOk = ($sf.ExitCode -ne 0) -and ($sf.Text -match 'sqlcmd finaliz') -and (Test-Path -LiteralPath $sqlFailOld) -and ($null -ne $sfs) -and ($sfs.status -eq 'FAILED') -and ($sfAlerts.Count -eq 1)
        Assert-Check "Real SQL error (sqlcmd -b) fails, alerts and preserves previous backups" $sfOk `
            "exit=$($sf.ExitCode), copiaConservada=$(Test-Path -LiteralPath $sqlFailOld), estado=$(if ($sfs) { $sfs.status } else { 'n/a' }), alertas=$($sfAlerts.Count)"
        Assert-Check "Real SQL error recorded as Event ID 1001" ((Get-FailureEvents -Since $sqlFailSince).Count -ge 1) "evento 1001"

        # ---------------- B5b: .bak creado pero RESTORE VERIFYONLY falla (archivo corrompido antes de verificar) ----------------
        Write-Host "`n--- B5b: RESTORE VERIFYONLY falla sobre un .bak corrompido ---" -ForegroundColor Yellow
        $injectDir = Join-Path $tempRoot "inject"
        New-Item -ItemType Directory -Path $injectDir -Force | Out-Null
        $injectPs1 = Join-Path $injectDir "inject-verify.ps1"
        $injectCmd = Join-Path $injectDir "sqlcmd-inject.cmd"
        $injectBody = @'
$ErrorActionPreference = 'Continue'
$real = $env:GYM_REAL_SQLCMD
$a = @($args)
$inst = $null; $inputFile = $null; $vars = @()
for ($i = 0; $i -lt $a.Count; $i++) {
    if ($a[$i] -ceq '-S') { $inst = $a[$i + 1]; $i++ }
    elseif ($a[$i] -ceq '-i') { $inputFile = $a[$i + 1]; $i++ }
    elseif ($a[$i] -ceq '-v') { $vars += $a[$i + 1]; $i++ }
}
$sql = Get-Content -LiteralPath $inputFile -Raw
$pattern = 'RESTORE\s+VERIFYONLY\s+FROM\s+DISK\s*=\s*@BackupFile\s+WITH\s+CHECKSUM\s*;'
if ($sql -notmatch $pattern) { Write-Output 'INJECT_ERROR=patron VERIFYONLY no encontrado'; exit 99 }
$mod = [regex]::Replace($sql, $pattern, "PRINT N'INJECT_BACKUP_FILE=' + @BackupFile; RETURN;")
$modFile = Join-Path $env:TEMP ("inject_" + [Guid]::NewGuid().ToString('N') + ".sql")
Set-Content -LiteralPath $modFile -Value $mod -Encoding UTF8
$vArgs = @()
foreach ($v in $vars) { $k, $val = $v -split '=', 2; $vArgs += @('-v', ($k + '="' + $val.Trim('"') + '"')) }
$o1 = @(& $real -S $inst -E -b -i $modFile @vArgs 2>&1 | ForEach-Object { [string]$_ })
Remove-Item -LiteralPath $modFile -Force -ErrorAction SilentlyContinue
$o1 | ForEach-Object { Write-Output $_ }
$line = $o1 | Where-Object { $_ -match '^\s*INJECT_BACKUP_FILE=(.+)$' } | Select-Object -First 1
if (-not $line) { Write-Output 'INJECT_ERROR=no se creo el respaldo'; exit 98 }
$bak = ([regex]::Match($line, '^\s*INJECT_BACKUP_FILE=(.+)$')).Groups[1].Value.Trim()
$fs = [System.IO.File]::Open($bak, 'Open', 'ReadWrite')
try {
    $buf = [byte[]](,0x5A * 65536)
    foreach ($frac in @(0.3, 0.5, 0.7)) { $fs.Position = [long]($fs.Length * $frac); $fs.Write($buf, 0, $buf.Length) }
} finally { $fs.Close() }
Write-Output "INJECT_CORRUPTED=$bak"
$o2 = @(& $real -S $inst -E -b -Q "RESTORE VERIFYONLY FROM DISK = N'$bak' WITH CHECKSUM;" 2>&1 | ForEach-Object { [string]$_ })
$code = $LASTEXITCODE
$o2 | ForEach-Object { Write-Output $_ }
Write-Output "INJECT_VERIFY_EXIT=$code"
exit $code
'@
        Set-Content -LiteralPath $injectPs1 -Value $injectBody -Encoding ASCII
        Set-Content -LiteralPath $injectCmd -Value ("@echo off`r`npowershell.exe -NoProfile -ExecutionPolicy Bypass -File `"%~dp0inject-verify.ps1`" %*`r`nexit /b %ERRORLEVEL%`r`n") -Encoding ASCII
        $vfDir = Join-Path $tempRoot "verify_fail"
        New-Item -ItemType Directory -Path $vfDir -Force | Out-Null
        $vfOld = New-OldBak -Dir $vfDir -Name "SistemaGimnasio_Full_20250101_000000_vfai0001.bak" -AgeDays 30
        $vfOutbox = Join-Path $secureRoot "verify_fail_outbox"
        $vfCfg = Join-Path $secureRoot "alert-config-verifyfail.json"
        Write-AlertConfig -Path $vfCfg -Outbox $vfOutbox
        $vfStatus = Join-Path $tempRoot "verify_fail_status.json"
        $vfSince = (Get-Date).AddSeconds(-2)
        $env:GYM_REAL_SQLCMD = $sqlcmdExe
        $vf = Invoke-PsFile -ScriptPath $backupPs1 -Arguments @("-ServerInstance", $origInst, "-BackupDirectory", $vfDir, "-SqlcmdPath", $injectCmd,
            "-StatusPath", $vfStatus, "-AlertScriptPath", $alertPs1, "-AlertConfigPath", $vfCfg)
        Remove-Item Env:\GYM_REAL_SQLCMD -ErrorAction SilentlyContinue
        $vfExit = ([regex]::Match($vf.Text, 'INJECT_VERIFY_EXIT=(-?\d+)')).Groups[1].Value
        $vfNew = @(Get-ChildItem -LiteralPath $vfDir -Filter "SistemaGimnasio_Full_*.bak" | Where-Object { $_.FullName -ne $vfOld })
        Assert-Check "Backup created but RESTORE VERIFYONLY fails on the corrupted .bak -> task fails" `
            ($vf.ExitCode -ne 0 -and $vf.Text -match 'INJECT_CORRUPTED=' -and $vfExit -ne '' -and $vfExit -ne '0' -and $vf.Text -notmatch 'BACKUP_VERIFIED=OK' -and $vf.Text -match 'sqlcmd finaliz') `
            "exit=$($vf.ExitCode), verifyExit=$vfExit, out=$(if ($vf.ExitCode -eq 0 -or $vfExit -eq '' -or $vfExit -eq '0') { $vf.Text } else { 'ok' })"
        Assert-Check "VERIFYONLY failure applies no retention (previous backups kept, unverified .bak left for analysis)" `
            ((Test-Path -LiteralPath $vfOld) -and $vfNew.Count -eq 1) "copiaPrevia=$(Test-Path -LiteralPath $vfOld), nuevosSinVerificar=$($vfNew.Count)"
        $vfs = Read-StatusJson -Path $vfStatus
        $vfAlerts = @(Get-ChildItem -LiteralPath $vfOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
        Assert-Check "VERIFYONLY failure alerts the responsible (status FAILED, outbox, Event ID 1001)" `
            ($null -ne $vfs -and $vfs.status -eq 'FAILED' -and $vfAlerts.Count -eq 1 -and (Get-FailureEvents -Since $vfSince).Count -ge 1) `
            "estado=$(if ($vfs) { $vfs.status } else { 'n/a' }), alertas=$($vfAlerts.Count)"

        # ---------------- B6: tarea programada real ----------------
        Write-Host "`n--- B6: Tarea programada real con fallo forzado ---" -ForegroundColor Yellow
        if ($isAdmin) {
            $taskName = "GymDrill_$runId"
            $taskPath = $drillTaskPath
            $taskBkDir = Join-Path $tempRoot "task_backups"
            $taskLogDir = Join-Path $tempRoot "task_state"
            $taskOutbox = Join-Path $secureRoot "task_outbox"
            $taskCfg = Join-Path $secureRoot "alert-config-task.json"
            Write-AlertConfig -Path $taskCfg -Outbox $taskOutbox
            $script:installDirToRemove = Join-Path $env:ProgramFiles "GymSystemCI_$runId"
            $taskInstall = Join-Path $script:installDirToRemove "Backup"

            # Registro real rechazado si sqlcmd.exe es escribible por usuarios no administradores
            $regBad = Invoke-DrillRegistration -TaskName $taskName -Arguments @("-BackupDirectory", $taskBkDir, "-LogDirectory", $taskLogDir, "-InstallDirectory", $taskInstall,
                "-NoSqlServiceAccount", "-SqlcmdPath", $unsafeSqlcmd, "-AlertConfigPath", $taskCfg)
            $badTask = Get-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction SilentlyContinue
            Assert-Check "Real registration aborts (no task, nothing installed) when sqlcmd.exe is user-writable" `
                ($regBad.ExitCode -ne 0 -and $regBad.Text -match 'RUTA_NO_PROTEGIDA' -and $null -eq $badTask -and -not (Test-Path -LiteralPath $taskInstall)) "exit=$($regBad.ExitCode)"

            # Registro real rechazado si InstallDirectory es subcarpeta de BackupDirectory (solapamiento)
            $realOverlapBk = Join-Path $script:installDirToRemove "OverlapBackups"
            $realOverlapInst = Join-Path $realOverlapBk "BackupCode"
            $regOverlap = Invoke-DrillRegistration -TaskName $taskName -Arguments @("-BackupDirectory", $realOverlapBk, "-LogDirectory", $taskLogDir, "-InstallDirectory", $realOverlapInst,
                "-NoSqlServiceAccount", "-SqlcmdPath", $sqlcmdExe, "-AlertConfigPath", $taskCfg)
            $overlapTask = Get-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction SilentlyContinue
            Assert-Check "Real registration aborts (no task, nothing installed) when InstallDirectory is inside BackupDirectory" `
                ($regOverlap.ExitCode -ne 0 -and $regOverlap.Text -match 'RUTA_SOLAPADA' -and $null -eq $overlapTask -and -not (Test-Path -LiteralPath $realOverlapInst)) "exit=$($regOverlap.ExitCode)"

            # Bandeja de reserva aislada fijada en la tarea: SYSTEM no hereda el %ProgramData% redirigido de este proceso, asi
            # que solo un parametro de la propia tarea evita que el notificador use %ProgramData%\GymSystem\BackupAlerts real.
            $b6ProgramData = Join-Path $secureRoot "B6ProgramData"
            Set-ProtectedAdminDirectory -Path $b6ProgramData
            $b6Fallback = Join-Path $secureRoot "b6_fallback_outbox"
            $fbAbsentBeforeReg = -not (Test-Path -LiteralPath $b6Fallback)
            $taskRegArgs = @("-BackupDirectory", $taskBkDir, "-LogDirectory", $taskLogDir, "-InstallDirectory", $taskInstall,
                "-NoSqlServiceAccount", "-SqlcmdPath", $sqlcmdExe, "-AlertConfigPath", $taskCfg, "-ServerInstance", $origInst)

            # Primer intento, con el mismo nombre, que falla justo al guardar la tarea: su carpeta contiene caracteres que Windows
            # no admite en rutas, asi que nunca puede crearse. El segundo tiene exito. La limpieza final debe eliminarla igualmente (antes quedaba registrada como tarea diaria de SYSTEM).
            $regFirst = Invoke-DrillRegistration -TaskName $taskName -Arguments $taskRegArgs -FallbackOutbox $b6Fallback -ProgramDataOverride $b6ProgramData -TaskPath "$drillTaskPath<?>\"
            $firstTask = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
            Assert-Check "First registration fails while saving the task (nothing registered)" `
                ($regFirst.ExitCode -ne 0 -and $regFirst.Text.Contains("TASK_ALERT_OUTBOX_PROTECTED=$taskOutbox") -and $regFirst.Text -match 'Register-ScheduledTask' -and $regFirst.Text -notmatch 'TASK_REGISTERED=' -and $null -eq $firstTask) `
                "exit=$($regFirst.ExitCode), tarea=$($null -ne $firstTask) out=$($regFirst.Text)"

            $reg = Invoke-DrillRegistration -TaskName $taskName -Arguments $taskRegArgs -FallbackOutbox $b6Fallback -ProgramDataOverride $b6ProgramData
            $task = Get-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction SilentlyContinue
            $taskArgs = if ($task) { [string]$task.Actions[0].Arguments } else { "" }
            $taskExe = if ($task) { [string]$task.Actions[0].Execute } else { "" }
            $regOk = ($reg.ExitCode -eq 0) -and ($null -ne $task) -and ($taskArgs -match '-RequireRestrictedAcl') -and ($taskArgs -match '-AllowedAclPrincipals "S-1-5-18"') -and
                     ($taskArgs -match [regex]::Escape("-File `"$taskInstall\Backup-Database.ps1`"")) -and ($taskArgs -match [regex]::Escape("$taskInstall\Send-BackupAlert.ps1")) -and
                     (-not $taskArgs.Contains($RepoRoot)) -and ($taskExe -match 'System32\\WindowsPowerShell\\v1\.0\\powershell\.exe$') -and ($task.Principal.UserId -match 'SYSTEM') -and
                     ($reg.Text -match 'PATH_PROTECTED=OK \(directorio de instalacion \(verificacion final\)\)')
            Assert-Check "Register-BackupTask registers the task running protected installed code (not the checkout), strict allowlist, final re-check" $regOk "exit=$($reg.ExitCode) args=$taskArgs out=$($reg.Text)"

            $instFiles = @("Backup-Database.ps1", "backup-database.sql", "Send-BackupAlert.ps1", "backup-alert.json") | ForEach-Object { Join-Path $taskInstall $_ }
            $instAcl = if (Test-Path -LiteralPath $taskInstall) { Get-Acl -LiteralPath $taskInstall } else { $null }
            $instSids = if ($instAcl) { @($instAcl.Access | Where-Object { $_.AccessControlType -eq 'Allow' } | ForEach-Object { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } | Select-Object -Unique) } else { @() }
            $instOk = ($null -ne $instAcl) -and $instAcl.AreAccessRulesProtected -and (@($instSids | Where-Object { @('S-1-5-18', 'S-1-5-32-544') -notcontains $_ }).Count -eq 0) -and
                      (@($instFiles | Where-Object { -not (Test-Path -LiteralPath $_) }).Count -eq 0) -and ($reg.Text -match 'PATH_PROTECTED=OK \(sqlcmd\.exe\)')
            Assert-Check "Installed code directory is writable only by SYSTEM/Administrators" $instOk "SIDs=$($instSids -join ','), protegida=$(if ($instAcl) { $instAcl.AreAccessRulesProtected } else { 'n/a' })"

            # Register-BackupTask creo y protegio las bandejas de alertas (configurada y reserva aislada) con escritura para la cuenta de la tarea (SYSTEM)
            $obAcl = if (Test-Path -LiteralPath $taskOutbox -PathType Container) { Get-Acl -LiteralPath $taskOutbox } else { $null }
            $obOwner = if ($obAcl) { $obAcl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value } else { "" }
            $obSids = if ($obAcl) { @($obAcl.Access | Where-Object { $_.AccessControlType -eq 'Allow' } | ForEach-Object { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } | Select-Object -Unique) } else { @() }
            $fbAcl = if (Test-Path -LiteralPath $b6Fallback -PathType Container) { Get-Acl -LiteralPath $b6Fallback } else { $null }
            $fbOwner = if ($fbAcl) { $fbAcl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value } else { "" }
            $obProtOk = ($null -ne $obAcl) -and $obAcl.AreAccessRulesProtected -and ($obOwner -eq 'S-1-5-32-544') -and
                        ($obSids -contains 'S-1-5-18') -and (@($obSids | Where-Object { @('S-1-5-18', 'S-1-5-32-544') -notcontains $_ }).Count -eq 0) -and
                        ($null -ne $fbAcl) -and $fbAcl.AreAccessRulesProtected -and ($fbOwner -eq 'S-1-5-32-544') -and
                        ($reg.Text -match [regex]::Escape("TASK_ALERT_OUTBOX_PROTECTED=$taskOutbox")) -and
                        ($reg.Text -match [regex]::Escape("TASK_ALERT_OUTBOX_PROTECTED=$b6Fallback")) -and
                        $fbAbsentBeforeReg
            Assert-Check "Register-BackupTask creates and protects alert outboxes (configured + isolated fallback) with task-account write access" $obProtOk `
                "outboxOwner=$obOwner, outboxSIDs=$($obSids -join ','), fallbackOwner=$fbOwner, reservaCreadaPorRegistro=$fbAbsentBeforeReg"

            # Re-registro con alertas previas en la bandeja de reserva aislada: conserva los archivos existentes y mantiene la ACL protegida
            $sentinelAlert = Join-Path $b6Fallback "backup-alert_preexistente_sentinel.txt"
            Set-Content -LiteralPath $sentinelAlert -Value "alerta-preexistente-no-borrar" -Encoding UTF8
            $regPreserve = Invoke-DrillRegistration -TaskName $taskName -Arguments $taskRegArgs -FallbackOutbox $b6Fallback -ProgramDataOverride $b6ProgramData
            $sentinelKept = (Test-Path -LiteralPath $sentinelAlert -PathType Leaf) -and ((Get-Content -LiteralPath $sentinelAlert -Raw) -match 'alerta-preexistente-no-borrar')
            $fbAclAfter = if (Test-Path -LiteralPath $b6Fallback -PathType Container) { Get-Acl -LiteralPath $b6Fallback } else { $null }
            Assert-Check "Re-registering task preserves preexisting alerts in fallback outbox and keeps ACL protected" `
                (($regPreserve.ExitCode -eq 0) -and $sentinelKept -and ($null -ne $fbAclAfter) -and $fbAclAfter.AreAccessRulesProtected) `
                "exit=$($regPreserve.ExitCode), sentinelKept=$sentinelKept, aclProtected=$(if ($fbAclAfter) { $fbAclAfter.AreAccessRulesProtected } else { 'n/a' })"

            Assert-Check "Register-BackupTask validates the alert config source before reading it" `
                ($reg.Text -match 'PATH_PROTECTED=OK \(configuracion de alertas\)') "out=$($reg.Text)"

            $taskAcl = Invoke-PsFile -ScriptPath $aclPs1 -Arguments @("-Path", $taskBkDir, "-VerifyOnly")
            Assert-Check "Registered task destination is restricted (SYSTEM/Administrators only)" ($taskAcl.ExitCode -eq 0) "exit=$($taskAcl.ExitCode)"

            # Fallo forzado: un .bak dentro del destino con lectura explicita para BUILTIN\Users
            # Nota de alcance: esta tarea SYSTEM valida el flujo de tarea/alerta, NO los permisos SQL de produccion (db_backupoperator + CREATE DATABASE ni NT SERVICE\MSSQL$SQLEXPRESS01).
            $taskLeak = New-OldBak -Dir $taskBkDir -Name "SistemaGimnasio_Full_20250103_000000_task0001.bak" -AgeDays 1
            Grant-TestAce -Path $taskLeak -Sid "S-1-5-32-545" -Rights Read

            # Falla cerrado: la tarea solo se arranca si su propia definicion apunta a rutas aisladas (se relee la registrada)
            $finalTask = Get-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction SilentlyContinue
            $finalArgs = if ($finalTask) { [string]$finalTask.Actions[0].Arguments } else { "" }
            $taskIsolated = $finalArgs.Contains("-AlertFallbackOutboxDirectory `"$b6Fallback`"") -and $finalArgs.Contains("-AlertConfigPath `"$taskInstall\backup-alert.json`"") -and
                            (-not (Test-Path -LiteralPath (Join-Path $b6ProgramData "GymSystem")))
            Assert-Check "Registered SYSTEM task carries the isolated fallback outbox and config in its own arguments" $taskIsolated "args=$finalArgs"

            if ($taskIsolated) {
                $taskSince = (Get-Date).AddSeconds(-2)
                $run = Invoke-DrillTask -TaskName $taskName
                $metrics.scheduledTaskResult = $run.LastTaskResult
                Assert-Check "Scheduled task run reports failure (LastTaskResult != 0)" ($run.Finished -and $run.LastTaskResult -ne 0) "LastTaskResult=$($run.LastTaskResult), estado=$($run.State)"
                $tAlerts = @(Get-ChildItem -LiteralPath $taskOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
                Assert-Check "Scheduled task failure alerts the responsible (outbox)" ($tAlerts.Count -ge 1) "alertas=$($tAlerts.Count)"
                $tStatus = Read-StatusJson -Path (Join-Path $taskLogDir "gym-backup-status.json")
                Assert-Check "Scheduled task failure writes status FAILED (foreign ACE on a .bak detected)" ($null -ne $tStatus -and $tStatus.status -eq 'FAILED' -and $tStatus.detail -match 'task0001\.bak') "estado=$(if ($tStatus) { $tStatus.status + ': ' + $tStatus.detail } else { 'n/a' })"
                Assert-Check "Scheduled task failure recorded as Event ID 1001" ((Get-FailureEvents -Since $taskSince).Count -ge 1) "evento 1001"

                # Segunda corrida como SYSTEM con la configuracion instalada danada: obliga al notificador a usar la reserva.
                # Sin -AlertFallbackOutboxDirectory en la tarea, SYSTEM la escribiria en %ProgramData%\GymSystem\BackupAlerts real.
                Set-Content -LiteralPath (Join-Path $taskInstall "backup-alert.json") -Value '{ "OutboxDirectory": "C:\\NoUsar", ' -Encoding UTF8
                $run2 = Invoke-DrillTask -TaskName $taskName
                $fbAlerts = @(Get-ChildItem -LiteralPath $b6Fallback -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue |
                    Where-Object { $t = Get-Content -LiteralPath $_.FullName -Raw; $t -match 'CONFIG_ALERTA=ERROR' -and $t -match 'task0001\.bak' })
                Assert-Check "SYSTEM task with a corrupt alert config delivers to the isolated fallback outbox" ($run2.Finished -and $run2.LastTaskResult -ne 0 -and $fbAlerts.Count -eq 1) `
                    "LastTaskResult=$($run2.LastTaskResult), estado=$($run2.State), alertasReserva=$($fbAlerts.Count)"
                $hostDirsNow = @(Get-HostBackupDirectories | Where-Object { Test-Path -LiteralPath $_ })
                Assert-Check "SYSTEM task never creates or writes the machine alert outbox (%ProgramData%\GymSystem)" ($hostDirsNow.Count -eq 0) "existentes=[$($hostDirsNow -join ', ')]"
            }
        } elseif (-not $RequireLive) {
            Write-Host "[INFO] Sin privilegios de Administrador: registro real de tarea no ejecutado (solo -WhatIf). En CI es obligatorio." -ForegroundColor Gray
        }
    } elseif (-not $RequireLive) {
        Write-Host "[INFO] sqlcmd/SqlLocalDB no disponibles: fase en vivo no ejecutada fuera de CI. Use -RequireLive para exigirla." -ForegroundColor Gray
    }

    $canaryTouched = @(@($canaryOutbox, $canaryPickup) | Where-Object { Test-Path -LiteralPath $_ })
    Assert-Check "No drill subprocess used the inherited GYM_BACKUP_ALERT_CONFIG (canary outbox and e-mail pickup untouched)" `
        ($env:GYM_BACKUP_ALERT_CONFIG -eq $canaryCfg -and $canaryTouched.Count -eq 0) "usadas=[$($canaryTouched -join ', ')]"
    # Ultima instruccion del cuerpo: si no se alcanza, queda en 0 y falla el minimo de comprobaciones
    $script:bodyChecks = $script:totalChecks
} catch {
    $pos = if ($_.InvocationInfo) { $_.InvocationInfo.PositionMessage } else { "" }
    Assert-Check "Unhandled exception guard in test-backup-drill.ps1" $false "Excepcion no controlada: $($_.Exception.Message) $pos"
} finally {
    $env:GYM_BACKUP_ALERT_CONFIG = $null
    # Por identificador de corrida y no por lo que cada paso creyo registrar: ningun intento puede dejar una tarea SYSTEM diaria
    $unregMsg = "sin tareas de la corrida $runId en $drillTaskPath"
    try { Remove-DrillTasks } catch { $unregMsg = $_.Exception.Message }
    $leftTasks = @(Get-DrillTasks)
    Assert-Check "Cleanup: no scheduled task of this run remains" ($leftTasks.Count -eq 0) "$unregMsg; restantes=[$(@($leftTasks | ForEach-Object { $_.TaskName }) -join ', ')]"
    if ($script:smbShareToRemove) {
        $shareMsg = "eliminado"
        try { Remove-SmbShare -Name $script:smbShareToRemove -Force -ErrorAction Stop } catch { $shareMsg = $_.Exception.Message }
        Assert-Check "Cleanup: temporary SMB share removed" ($null -eq (Get-SmbShare -Name $script:smbShareToRemove -ErrorAction SilentlyContinue)) $shareMsg
    }
    if ($script:installDirToRemove -and (Test-Path -LiteralPath $script:installDirToRemove)) {
        $rmMsg = "eliminado"
        try { Remove-Item -LiteralPath $script:installDirToRemove -Recurse -Force -ErrorAction Stop } catch { $rmMsg = $_.Exception.Message }
        Assert-Check "Cleanup: protected install directory removed" (-not (Test-Path -LiteralPath $script:installDirToRemove)) $rmMsg
    }
    if ($script:ownerTestDirToRemove -and (Test-Path -LiteralPath $script:ownerTestDirToRemove)) {
        $ownRmMsg = "eliminado"
        try { Remove-Item -LiteralPath $script:ownerTestDirToRemove -Recurse -Force -ErrorAction Stop } catch { $ownRmMsg = $_.Exception.Message }
        Assert-Check "Cleanup: owner test parent directory removed" (-not (Test-Path -LiteralPath $script:ownerTestDirToRemove)) $ownRmMsg
    }
    if ($script:secureRootToRemove -and (Test-Path -LiteralPath $script:secureRootToRemove)) {
        $secRmMsg = "eliminado"
        try { Remove-Item -LiteralPath $script:secureRootToRemove -Recurse -Force -ErrorAction Stop } catch { $secRmMsg = $_.Exception.Message }
        Assert-Check "Cleanup: protected test directory removed" (-not (Test-Path -LiteralPath $script:secureRootToRemove)) $secRmMsg
    }
    if ($script:stdUserToRemove) {
        $usrOk = $true; $usrMsg = "eliminado"
        try { Remove-LocalUser -Name $script:stdUserToRemove -ErrorAction Stop } catch { $usrOk = $false; $usrMsg = $_.Exception.Message }
        Assert-Check "Cleanup: temporary standard test user removed" ($usrOk -and $null -eq (Get-LocalUser -Name $script:stdUserToRemove -ErrorAction SilentlyContinue)) $usrMsg
    }
    if ($sqllocaldb) {
        foreach ($inst in $instancesCreated) {
            $null = Invoke-Native -Exe $sqllocaldb -Arguments @("stop", $inst, "-k")
            $del = Invoke-Native -Exe $sqllocaldb -Arguments @("delete", $inst)
            Assert-Check "Cleanup: LocalDB instance $inst deleted" ($del.ExitCode -eq 0) "exit=$($del.ExitCode) $($del.Text)"
        }
    }
    if ($tempRoot -and (Test-Path -LiteralPath $tempRoot)) {
        $tmpMsg = "eliminado"
        try { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction Stop } catch { $tmpMsg = $_.Exception.Message }
        Assert-Check "Cleanup: temporary drill directory removed" (-not (Test-Path -LiteralPath $tempRoot)) $tmpMsg
    }
    # La comprobacion previa exigio que no hubiera ninguno: cualquiera que exista ahora lo creo el simulacro
    $markersAfter = @()
    try { $markersAfter = @(Get-HostBackupMarkers) } catch { $markersAfter = @("comprobacion fallida: $($_.Exception.Message)") }
    Assert-Check "Drill left no trace in the machine backup outbox, config, install directory, tasks or environment" ($markersAfter.Count -eq 0) "encontrados=[$($markersAfter -join '; ')]"
}

# Numero exacto de comprobaciones del cuerpo, sin las de limpieza: estas se ejecutan tambien tras una terminacion prematura y
# su numero depende de lo que se llego a crear. Al anadir o quitar comprobaciones hay que actualizarlo.
$minimumChecks = if ($RequireLive) { 119 } else { 78 }
Write-Host "Comprobaciones del cuerpo: $($script:bodyChecks) (minimo $minimumChecks)"
if ($script:bodyChecks -lt $minimumChecks) {
    Assert-Check "Minimum executed check count ($minimumChecks)" $false "El cuerpo del simulacro completo $($script:bodyChecks) comprobaciones (terminacion prematura o bloque omitido)."
}

# ---------------- Resumen (JSON + Markdown + GITHUB_STEP_SUMMARY) ----------------
function Format-Verdict { param($Value, $Limit) if ($null -eq $Value) { return "No medido" } if ($Value -le $Limit) { return "Cumple" } return "NO cumple" }
$rtoLimitSec = $RtoTargetMinutes * 60
$rpoLimitSec = $RpoTargetHours * 3600
$md = @(
    "## Simulacro medido de respaldo y restauracion (Issue #7)",
    "",
    "Datos sinteticos; origen ``$($metrics.sourceInstance)`` -> destino ``$($metrics.destinationInstance)``. Objetivos: $($metrics.targetsStatus).",
    "",
    "| Metrica | Objetivo | Medido | Resultado |",
    "| :--- | :--- | :--- | :--- |",
    "| Respaldo + VERIFYONLY | Informativo | $($metrics.backupSeconds) s ($($metrics.backupBytes) bytes) | - |",
    "| RTO (restauracion en otra instancia + CHECKDB + comparacion de checksums) | <= $RtoTargetMinutes min | $($metrics.rtoSeconds) s | $(Format-Verdict $metrics.rtoSeconds $rtoLimitSec) |",
    "| RPO medido (incidente - punto de recuperacion) | <= $RpoTargetHours h | $($metrics.rpoSeconds) s; $($metrics.lostRowsMeasured) filas posteriores al respaldo perdidas | $(Format-Verdict $metrics.rpoSeconds $rpoLimitSec) |",
    "| RPO teorico de peor caso con respaldo diario (NO medido) | <= $RpoTargetHours h | 24 h si todas las corridas tienen exito; ~48 h si falla una corrida y nadie actua antes de la siguiente (la alerta 1001/bandeja permite intervenir) | Teorico |",
    "| Tablas comparadas (filas + CHECKSUM_AGG) | Todas iguales | $($metrics.tablesCompared) | $(if ($metrics.tablesCompared) { 'Ver checks' } else { 'No medido' }) |",
    "| Tarea programada con fallo forzado (SYSTEM, sin SQL de produccion) | Alerta + LastTaskResult != 0 | LastTaskResult=$($metrics.scheduledTaskResult) | $(if ($null -ne $metrics.scheduledTaskResult -and $metrics.scheduledTaskResult -ne 0) { 'Alerta emitida' } else { 'No medido' }) |",
    "",
    "> **Alcance de la tarea programada en el simulacro:** $($metrics.scheduledTaskScope)",
    ">",
    "> **Alcance del caso S4U (``-TaskAccount``):** $($metrics.s4uCheckScope)",
    "",
    "Checks: **$($script:passedChecks)/$($script:totalChecks)** superados, $($script:failedChecks) fallidos."
)
$mdText = $md -join [Environment]::NewLine
$resultObj = [ordered]@{ metrics = $metrics; totalChecks = $script:totalChecks; passedChecks = $script:passedChecks; failedChecks = $script:failedChecks; checks = $script:checkLog }
try {
    ($resultObj | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath (Join-Path $ResultDirectory "backup-drill-result.json") -Encoding UTF8
    $mdText | Set-Content -LiteralPath (Join-Path $ResultDirectory "backup-drill-summary.md") -Encoding UTF8
    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_STEP_SUMMARY)) {
        $mdText | Out-File -FilePath $env:GITHUB_STEP_SUMMARY -Encoding utf8 -Append
    }
} catch {
    Assert-Check "Drill summary written (JSON, Markdown, GITHUB_STEP_SUMMARY)" $false "No se pudo escribir el resumen del simulacro: $($_.Exception.Message)"
}
Write-Host "`n$mdText"

Write-Host "`n====================================================" -ForegroundColor Cyan
Write-Host " Backup Drill Tests Executed: $($script:totalChecks) (Passed: $($script:passedChecks), Failed: $($script:failedChecks))" -ForegroundColor Cyan
if ($script:failedChecks -eq 0) {
    Write-Host " Backup Drill Tests Result: ALL CHECKS PASSED ($($script:passedChecks)/$($script:totalChecks))" -ForegroundColor Green
    exit 0
} else {
    Write-Host " Backup Drill Tests Result: $($script:failedChecks) CHECK(S) FAILED" -ForegroundColor Red
    exit 1
}
