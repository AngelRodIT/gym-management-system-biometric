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
    Fase B (en vivo; obligatoria con -RequireLive, sin SKIP):
      B1. Crea dos instancias LocalDB privadas (origen y destino) y carga el esquema database/SistemaGimnasio.sql con
          datos sinteticos.
      B2. Respaldo real con Backup-Database.ps1 (sqlcmd -b, CHECKSUM, VERIFYONLY, ACL en lista blanca, retencion).
      B3. Escrituras posteriores al respaldo (perdida simulada) e incidente declarado.
      B4. Restauracion en la instancia destino con scripts/restore-drill.sql, comparacion de conteos y checksums de
          todas las tablas, medicion de RTO y RPO frente a objetivos configurables.
      B5. Fallo SQL real (base inexistente) con sqlcmd -b: codigo != 0, alerta y copias previas conservadas.
      B6. Tarea programada real (requiere Administrador): registro, ejecucion forzada con fallo y verificacion de la
          alerta (bandeja, estado FAILED, LastTaskResult != 0, evento 1001); despues se elimina.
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
    [int]$LostPayments = 7,
    [int]$LostVisits = 5
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = if ($PSScriptRoot) { Split-Path -Parent $PSScriptRoot } else { (Get-Location).Path }
}
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).ProviderPath

$script:totalChecks = 0
$script:passedChecks = 0
$script:failedChecks = 0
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
    param([string]$ScriptPath, [object[]]$Arguments = @())
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $raw = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $ScriptPath @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    $lines = @($raw | ForEach-Object { if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ } })
    return [PSCustomObject]@{ ExitCode = $code; Lines = $lines; Text = ($lines -join "`n") }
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

function Read-StatusJson {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json) } catch { return $null }
}

function Write-AlertConfig {
    param([string]$Path, [string]$Outbox)
    ([ordered]@{ OutboxDirectory = $Outbox } | ConvertTo-Json) | Set-Content -LiteralPath $Path -Encoding UTF8
}

$scriptsDir   = Join-Path $RepoRoot "scripts"
$backupPs1    = Join-Path $scriptsDir "Backup-Database.ps1"
$registerPs1  = Join-Path $scriptsDir "Register-BackupTask.ps1"
$aclPs1       = Join-Path $scriptsDir "Set-BackupDirectoryAcl.ps1"
$alertPs1     = Join-Path $scriptsDir "Send-BackupAlert.ps1"
$drillSql     = Join-Path $scriptsDir "restore-drill.sql"
$schemaSql    = Join-Path $RepoRoot "database\SistemaGimnasio.sql"

$baseTemp = if (-not [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP) -and (Test-Path -LiteralPath $env:RUNNER_TEMP)) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
$runId = [Guid]::NewGuid().ToString("N").Substring(0, 8)
$tempRoot = Join-Path $baseTemp ("GymBackupDrill_" + $runId)
New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
if ([string]::IsNullOrWhiteSpace($ResultDirectory)) { $ResultDirectory = Join-Path $baseTemp "backup-drill-results" }
New-Item -ItemType Directory -Path $ResultDirectory -Force | Out-Null

$currentSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$isAdmin = ([System.Security.Principal.WindowsPrincipal][System.Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)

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
}

$sqllocaldb = $null
$instancesCreated = New-Object System.Collections.Generic.List[string]
$taskToRemove = $null

Write-Host "====================================================" -ForegroundColor Cyan
Write-Host " Simulacro medido de respaldo/restauracion (Issue #7)" -ForegroundColor Cyan
Write-Host " Repo: $RepoRoot | Admin: $isAdmin | RequireLive: $RequireLive" -ForegroundColor Cyan
Write-Host "====================================================" -ForegroundColor Cyan

try {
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
              ($wi.Text -match 'TASK_PLAN_TRIGGER=Daily 23:15') -and ($wi.Text -match 'TASK_WHATIF=NO_CHANGES')
    Assert-Check "Register-BackupTask -WhatIf prints full task plan" $planOk `
        $(if ($planOk) { "Plan con Backup-Database.ps1, -RequireRestrictedAcl, -AllowedAclPrincipals, -StatusPath, -LogPath y Send-BackupAlert.ps1; disparador diario 23:15" } else { "exit=$($wi.ExitCode) out=$($wi.Text)" })
    $taskAbsent = $null -eq (Get-ScheduledTask -TaskName $whatIfTaskName -ErrorAction SilentlyContinue)
    $dirAbsent = -not (Test-Path -LiteralPath $whatIfDir)
    Assert-Check "Register-BackupTask -WhatIf changes nothing" ($taskAbsent -and $dirAbsent) `
        "tareaRegistrada=$(-not $taskAbsent), directorioCreado=$(-not $dirAbsent)"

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
    $deny = Invoke-PsFile -ScriptPath $backupPs1 -Arguments @("-BackupDirectory", $aclDir, "-RequireRestrictedAcl", "-AllowedAclPrincipals", $currentSid)
    $newBaks = @(Get-ChildItem -LiteralPath $aclDir -Filter "SistemaGimnasio_Full_*.bak" | Where-Object { $_.FullName -ne $aclOld })
    $denyOk = ($deny.ExitCode -ne 0) -and ($deny.Text -match 'ERROR DE SEGURIDAD DE DESTINO') -and ($deny.Text -match 'S-1-5-4') -and (Test-Path -LiteralPath $aclOld) -and ($newBaks.Count -eq 0)
    Assert-Check "Backup-Database fails closed when a non-allowlisted principal (INTERACTIVE) has access" $denyOk `
        "exit=$($deny.ExitCode), copiaPreviaConservada=$(Test-Path -LiteralPath $aclOld), nuevos=$($newBaks.Count)"

    # =========================================================
    # A5. Fallo -> alerta (estado, bandeja, bitacora, evento 1001) y copias conservadas
    # =========================================================
    Write-Host "`n--- A5: Fallo de respaldo produce alerta ---" -ForegroundColor Yellow
    $failDir = Join-Path $tempRoot "fail_alert"
    $failOutbox = Join-Path $tempRoot "fail_alert_outbox"
    New-Item -ItemType Directory -Path $failDir -Force | Out-Null
    $failOld = New-OldBak -Dir $failDir -Name "SistemaGimnasio_Full_20250101_000000_fail0001.bak" -AgeDays 30
    $failCfg = Join-Path $tempRoot "alert-config-fail.json"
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
    # A6. Correo opcional sin secretos: fallo de envio queda registrado
    # =========================================================
    Write-Host "`n--- A6: Send-BackupAlert.ps1 con SMTP configurado ---" -ForegroundColor Yellow
    $mailOutbox = Join-Path $tempRoot "mail_outbox"
    $mailCfg = Join-Path $tempRoot "alert-config-mail.json"
    ([ordered]@{ OutboxDirectory = $mailOutbox; Smtp = [ordered]@{ Server = "127.0.0.1"; Port = 2599; From = "respaldos@gimnasio.invalid"; To = @("responsable@gimnasio.invalid") } } | ConvertTo-Json -Depth 3) |
        Set-Content -LiteralPath $mailCfg -Encoding UTF8
    $mr = Invoke-PsFile -ScriptPath $alertPs1 -Arguments @("-Subject", "[ALERTA RESPALDO] prueba", "-Message", "fallo sintetico", "-ConfigPath", $mailCfg)
    $mailFiles = @(Get-ChildItem -LiteralPath $mailOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
    $mailText = if ($mailFiles.Count -gt 0) { Get-Content -LiteralPath $mailFiles[0].FullName -Raw } else { "" }
    Assert-Check "Optional SMTP alert keeps outbox copy and reports send failure (exit 2)" ($mr.ExitCode -eq 2 -and $mailText -match 'ENVIO_CORREO=FALLO') "exit=$($mr.ExitCode), archivos=$($mailFiles.Count)"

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
;WITH n AS (SELECT TOP (__MEMBERS__) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i FROM sys.all_objects a CROSS JOIN sys.all_objects b)
INSERT INTO dbo.Miembros (nombre, telefono, direccion, edad, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia, huella)
SELECT CONCAT(N'Socio Sintetico ', i), CONCAT(N'555', RIGHT(CONCAT(N'0000000', i), 7)), N'Domicilio sintetico', 18 + (i % 50), N'Activo',
       DATEADD(DAY, -(i % 365), '2026-11-30'), DATEADD(DAY, -(i % 30), '2026-11-30'), DATEADD(DAY, 30 - (i % 30), '2026-11-30'), (i % 3) + 1, NULL
FROM n;
;WITH n AS (SELECT TOP (__PAYMENTS__) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i FROM sys.all_objects a CROSS JOIN sys.all_objects b)
INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto)
SELECT (i % 3) + 1, (i % __MEMBERS__) + 1, DATEADD(MINUTE, -7 * i, '2026-11-30T21:00:00'), CASE i % 3 WHEN 0 THEN 500.00 WHEN 1 THEN 1350.00 ELSE 4800.00 END
FROM n;
;WITH n AS (SELECT TOP (__VISITS__) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i FROM sys.all_objects a CROSS JOIN sys.all_objects b)
INSERT INTO dbo.Visitas (nombre, fecha, precio)
SELECT CONCAT(N'Visitante Sintetico ', i), DATEADD(MINUTE, -11 * i, '2026-11-30T21:00:00'), 80.00
FROM n;
'@
        $seedSql = $seedSql.Replace("__MEMBERS__", [string]$SyntheticMembers).Replace("__PAYMENTS__", [string]$SyntheticPayments).Replace("__VISITS__", [string]$SyntheticVisits)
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
        Assert-Check "Source fingerprint captured (all user tables)" ($fpBefore.ExitCode -eq 0 -and $fpBefore.Map.Count -ge 5 -and $pagosBefore -eq $SyntheticPayments) "tablas=$($fpBefore.Map.Count), pagos=$pagosBefore"

        # ---------------- B2: respaldo real ----------------
        Write-Host "`n--- B2: Respaldo real con Backup-Database.ps1 ---" -ForegroundColor Yellow
        $bkDir = Join-Path $tempRoot "backups"
        New-Item -ItemType Directory -Path $bkDir -Force | Out-Null
        $aclLive = Invoke-PsFile -ScriptPath $aclPs1 -Arguments @("-Path", $bkDir, "-ServiceAccount", $currentSid)
        Assert-Check "Backup destination restricted to SYSTEM/Administrators/service account" ($aclLive.ExitCode -eq 0 -and $aclLive.Text -match 'ACL_RESTRICTED=OK') "exit=$($aclLive.ExitCode)"
        $oldExpired = New-OldBak -Dir $bkDir -Name "SistemaGimnasio_Full_20250101_000000_old00001.bak" -AgeDays 30
        $oldRecent = New-OldBak -Dir $bkDir -Name "SistemaGimnasio_Full_20250102_000000_new00001.bak" -AgeDays 2
        $liveOutbox = Join-Path $tempRoot "live_outbox"
        $liveCfg = Join-Path $tempRoot "alert-config-live.json"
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
        $lostSql = "SET NOCOUNT ON; " +
            "INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto) SELECT TOP ($LostPayments) 1, 1, GETDATE(), 500.00 FROM sys.all_objects; " +
            "INSERT INTO dbo.Visitas (nombre, fecha, precio) SELECT TOP ($LostVisits) N'Visitante Posterior Sintetico', GETDATE(), 80.00 FROM sys.all_objects;"
        $lost = Invoke-Native -Exe $sqlcmdExe -Arguments @("-S", $origInst, "-E", "-b", "-I", "-d", "SistemaGimnasio", "-Q", $lostSql)
        $fpAfterWrites = Get-Fingerprint -Instance $origInst -Database "SistemaGimnasio"
        $incidentUtc = (Get-Date).ToUniversalTime()
        Assert-Check "Post-backup synthetic writes committed on source" ($lost.ExitCode -eq 0 -and $fpAfterWrites.Map['dbo.Pagos'].Count -eq ($SyntheticPayments + $LostPayments)) "exit=$($lost.ExitCode)"

        # ---------------- B4: restauracion en otra instancia ----------------
        Write-Host "`n--- B4: Restauracion en instancia destino $destInst ---" -ForegroundColor Yellow
        $rtoWatch = [System.Diagnostics.Stopwatch]::StartNew()
        $rs = Invoke-Native -Exe $sqlcmdExe -Arguments @("-S", $destInst, "-E", "-b", "-v", "BackupFile=`"$bakFile`"", "-v", "ConfirmOverwriteExistingDrillDb=`"NO`"", "-i", $drillSql)
        $fpRestored = Get-Fingerprint -Instance $destInst -Database "SistemaGimnasio_Drill"
        $rtoWatch.Stop()
        $rsOk = ($rs.ExitCode -eq 0) -and ($rs.Text -match 'DRILL_STATUS=OK')
        Assert-Check "restore-drill.sql restored the backup on a different instance (VERIFYONLY + CHECKDB)" $rsOk `
            $(if ($rsOk) { "DRILL_STATUS=OK en $destInst" } else { "exit=$($rs.ExitCode) out=$($rs.Text)" })

        $mismatch = @()
        foreach ($k in $fpBefore.Map.Keys) {
            $b = $fpBefore.Map[$k]
            $r = if ($fpRestored.Map.Contains($k)) { $fpRestored.Map[$k] } else { $null }
            if ($null -eq $r -or $r.Count -ne $b.Count -or $r.Checksum -ne $b.Checksum) { $mismatch += $k }
        }
        $metrics.tablesCompared = $fpBefore.Map.Count
        Assert-Check "Restored rows and checksums match the source at backup time (all tables)" ($fpRestored.ExitCode -eq 0 -and $mismatch.Count -eq 0 -and $fpRestored.Map.Count -eq $fpBefore.Map.Count) `
            "tablas=$($fpBefore.Map.Count), diferencias=[$($mismatch -join ', ')]"

        $lostPagos = $fpAfterWrites.Map['dbo.Pagos'].Count - $fpRestored.Map['dbo.Pagos'].Count
        $lostVis = $fpAfterWrites.Map['dbo.Visitas'].Count - $fpRestored.Map['dbo.Visitas'].Count
        $metrics.lostRowsMeasured = $lostPagos + $lostVis
        Assert-Check "Measured data loss equals writes after the backup" ($lostPagos -eq $LostPayments -and $lostVis -eq $LostVisits) "pagosPerdidos=$lostPagos, visitasPerdidas=$lostVis"

        $metrics.rtoSeconds = [math]::Round($rtoWatch.Elapsed.TotalSeconds, 2)
        $metrics.rpoSeconds = [math]::Round(($incidentUtc - $recoveryPointUtc).TotalSeconds, 2)
        Assert-Check "Measured RTO within target ($RtoTargetMinutes min)" ($metrics.rtoSeconds -le ($RtoTargetMinutes * 60)) "RTO medido=$($metrics.rtoSeconds) s"
        Assert-Check "Measured RPO within target ($RpoTargetHours h)" ($metrics.rpoSeconds -le ($RpoTargetHours * 3600)) "RPO medido=$($metrics.rpoSeconds) s ($($metrics.lostRowsMeasured) filas posteriores al respaldo)"
        Assert-Check "Worst-case RPO with daily schedule within target" ($metrics.rpoScheduleHours -le $RpoTargetHours) "frecuencia diaria=24 h vs objetivo $RpoTargetHours h"

        # ---------------- B5: fallo SQL real con -b ----------------
        Write-Host "`n--- B5: Fallo SQL real (base inexistente en destino) ---" -ForegroundColor Yellow
        $sqlFailDir = Join-Path $tempRoot "sql_fail"
        New-Item -ItemType Directory -Path $sqlFailDir -Force | Out-Null
        $sqlFailOld = New-OldBak -Dir $sqlFailDir -Name "SistemaGimnasio_Full_20250101_000000_sqlf0001.bak" -AgeDays 30
        $sqlFailOutbox = Join-Path $tempRoot "sql_fail_outbox"
        $sqlFailCfg = Join-Path $tempRoot "alert-config-sqlfail.json"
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

        # ---------------- B6: tarea programada real ----------------
        Write-Host "`n--- B6: Tarea programada real con fallo forzado ---" -ForegroundColor Yellow
        if ($isAdmin) {
            $taskName = "GymDrill_$runId"
            $taskPath = "\GymSystemCI\"
            $taskBkDir = Join-Path $tempRoot "task_backups"
            $taskLogDir = Join-Path $tempRoot "task_state"
            $taskOutbox = Join-Path $tempRoot "task_outbox"
            $taskCfg = Join-Path $tempRoot "alert-config-task.json"
            Write-AlertConfig -Path $taskCfg -Outbox $taskOutbox
            $reg = Invoke-PsFile -ScriptPath $registerPs1 -Arguments @("-BackupDirectory", $taskBkDir, "-LogDirectory", $taskLogDir,
                "-TaskName", $taskName, "-TaskPath", $taskPath, "-NoSqlServiceAccount", "-SqlcmdPath", "C:\inexistente\sqlcmd.exe",
                "-AlertConfigPath", $taskCfg, "-ServerInstance", $origInst)
            $task = Get-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction SilentlyContinue
            if ($task) { $taskToRemove = @{ Name = $taskName; Path = $taskPath } }
            $taskArgs = if ($task) { [string]$task.Actions[0].Arguments } else { "" }
            $regOk = ($reg.ExitCode -eq 0) -and ($null -ne $task) -and ($taskArgs -match '-RequireRestrictedAcl') -and ($taskArgs -match 'Send-BackupAlert\.ps1') -and ($task.Principal.UserId -match 'SYSTEM')
            Assert-Check "Register-BackupTask registers the daily task (SYSTEM, restricted ACL, alert script)" $regOk "exit=$($reg.ExitCode) out=$($reg.Text)"
            $taskAcl = Invoke-PsFile -ScriptPath $aclPs1 -Arguments @("-Path", $taskBkDir, "-VerifyOnly")
            Assert-Check "Registered task destination is restricted (SYSTEM/Administrators only)" ($taskAcl.ExitCode -eq 0) "exit=$($taskAcl.ExitCode)"

            if ($task) {
                $taskSince = (Get-Date).AddSeconds(-2)
                Start-ScheduledTask -TaskName $taskName -TaskPath $taskPath
                $deadline = (Get-Date).AddSeconds(150)
                $info = $null
                do {
                    Start-Sleep -Seconds 3
                    $info = Get-ScheduledTaskInfo -TaskName $taskName -TaskPath $taskPath
                    $state = (Get-ScheduledTask -TaskName $taskName -TaskPath $taskPath).State
                } while ((Get-Date) -lt $deadline -and ($state -eq 'Running' -or $info.LastRunTime -lt $taskSince))
                $metrics.scheduledTaskResult = $info.LastTaskResult
                Assert-Check "Scheduled task run reports failure (LastTaskResult != 0)" ($info.LastTaskResult -ne 0 -and $info.LastTaskResult -ne 267009 -and $info.LastTaskResult -ne 267011) "LastTaskResult=$($info.LastTaskResult), estado=$state"
                $tAlerts = @(Get-ChildItem -LiteralPath $taskOutbox -Filter "backup-alert_*.txt" -ErrorAction SilentlyContinue)
                Assert-Check "Scheduled task failure alerts the responsible (outbox)" ($tAlerts.Count -ge 1) "alertas=$($tAlerts.Count)"
                $tStatus = Read-StatusJson -Path (Join-Path $taskLogDir "gym-backup-status.json")
                Assert-Check "Scheduled task failure writes status FAILED" ($null -ne $tStatus -and $tStatus.status -eq 'FAILED') "estado=$(if ($tStatus) { $tStatus.status } else { 'n/a' })"
                Assert-Check "Scheduled task failure recorded as Event ID 1001" ((Get-FailureEvents -Since $taskSince).Count -ge 1) "evento 1001"
            }
        } elseif (-not $RequireLive) {
            Write-Host "[INFO] Sin privilegios de Administrador: registro real de tarea no ejecutado (solo -WhatIf). En CI es obligatorio." -ForegroundColor Gray
        }
    } elseif (-not $RequireLive) {
        Write-Host "[INFO] sqlcmd/SqlLocalDB no disponibles: fase en vivo no ejecutada fuera de CI. Use -RequireLive para exigirla." -ForegroundColor Gray
    }
} catch {
    $pos = if ($_.InvocationInfo) { $_.InvocationInfo.PositionMessage } else { "" }
    Assert-Check "Unhandled exception guard in test-backup-drill.ps1" $false "Excepcion no controlada: $($_.Exception.Message) $pos"
} finally {
    if ($taskToRemove) {
        try { Unregister-ScheduledTask -TaskName $taskToRemove.Name -TaskPath $taskToRemove.Path -Confirm:$false -ErrorAction Stop } catch { Write-Warning "No se pudo eliminar la tarea de prueba: $($_.Exception.Message)" }
    }
    if ($sqllocaldb) {
        foreach ($inst in $instancesCreated) {
            $null = Invoke-Native -Exe $sqllocaldb -Arguments @("stop", $inst, "-k")
            $null = Invoke-Native -Exe $sqllocaldb -Arguments @("delete", $inst)
        }
    }
    if ($tempRoot -and (Test-Path -LiteralPath $tempRoot)) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$minimumChecks = if ($RequireLive) { 43 } else { 17 }
if ($script:totalChecks -lt $minimumChecks) {
    Assert-Check "Minimum executed check count ($minimumChecks)" $false "Solo se ejecutaron $($script:totalChecks) comprobaciones (posible terminacion prematura)."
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
    "| RPO peor caso con respaldo diario | <= $RpoTargetHours h | $($metrics.rpoScheduleHours) h | $(Format-Verdict ($metrics.rpoScheduleHours * 3600) $rpoLimitSec) |",
    "| Tablas comparadas (filas + CHECKSUM_AGG) | Todas iguales | $($metrics.tablesCompared) | $(if ($metrics.tablesCompared) { 'Ver checks' } else { 'No medido' }) |",
    "| Tarea programada con fallo forzado | Alerta + LastTaskResult != 0 | LastTaskResult=$($metrics.scheduledTaskResult) | $(if ($null -ne $metrics.scheduledTaskResult -and $metrics.scheduledTaskResult -ne 0) { 'Alerta emitida' } else { 'No medido' }) |",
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
    Write-Warning "No se pudo escribir el resumen del simulacro: $($_.Exception.Message)"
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
