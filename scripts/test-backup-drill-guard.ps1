<#
.SYNOPSIS
    Comprueba que scripts/test-backup-drill.ps1 aborta, sin modificar nada, en un equipo con respaldo configurado (Issue #70).
.DESCRIPTION
    Ejecuta el simulacro completo (no un modo de prueba) en un subproceso ante cada indicio de respaldo configurado:
      G1. GYM_BACKUP_ALERT_CONFIG apuntando a un JSON valido con correo.
      G2. Bandeja y backup-alert.json en %ProgramData%\GymSystem (con %ProgramData% redirigido a una carpeta temporal).
      G3. Tarea programada que ejecuta Backup-Database.ps1 en otra carpeta del Programador (creada deshabilitada).
      G3b/G3c. Tarea disparada por el evento GymSystemBackup/1001, o por el registro Application sin filtrar por origen,
          que no ejecuta ningun script de respaldo (un evento sintetico la arrancaria). Una de otro origen no cuenta.
      G3d. Codigo instalado en la carpeta de programas de 64 bits (%ProgramW6432%), que PowerShell de 32 bits no ve como
          %ProgramFiles%.
      G4. -ResultDirectory dentro de la carpeta reservada al respaldo real.
    En todos exige codigo 3, el motivo en la salida, los elementos plantados intactos y ningun rastro del simulacro
    (carpetas, usuarios locales ni tareas). Nunca escribe en las rutas reales del respaldo. Requiere Administrador.
#>
[CmdletBinding()]
param([string]$RepoRoot)

$ErrorActionPreference = "Stop"
if ([string]::IsNullOrWhiteSpace($RepoRoot)) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
$drillPs1 = Join-Path $RepoRoot "scripts\test-backup-drill.ps1"
$script:total = 0
$script:failed = 0

function Assert-Check {
    param([string]$Name, [bool]$Success, [string]$Message)
    $script:total++
    if ($Success) { Write-Host "[PASS] $($Name): $Message" -ForegroundColor Green }
    else { $script:failed++; Write-Host "[FAIL] $($Name): $Message" -ForegroundColor Red }
}

function Get-TreeState {
    # La fecha se consulta por ruta y no se toma del listado: NTFS actualiza con retraso la copia que guarda la carpeta
    # superior, y Get-ChildItem puede devolver una fecha vieja de una subcarpeta recien modificada por este mismo script.
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return "AUSENTE" }
    return (@(Get-ChildItem -LiteralPath $Path -Recurse -Force | Sort-Object FullName | ForEach-Object {
        $hash = if ($_.PSIsContainer) { "dir" } else { (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash }
        "$($_.FullName)|$([System.IO.File]::GetLastWriteTimeUtc($_.FullName).Ticks)|$hash|$((Get-Acl -LiteralPath $_.FullName).Sddl)"
    }) -join "`n")
}

function Get-DrillTrace {
    # Todo lo que el simulacro crea al empezar, para detectar cualquier cambio respecto al estado previo
    $programData = [Environment]::GetFolderPath('CommonApplicationData')
    $items = @(Get-ChildItem -LiteralPath $programData, $env:ProgramFiles -Force | Where-Object { $_.Name -like 'GymSystem*' } | ForEach-Object { $_.FullName })
    $items += @(Get-LocalUser | Where-Object { $_.Name -like 'GymStd*' } | ForEach-Object { "usuario $($_.Name)" })
    $items += @(Get-ScheduledTask | Where-Object { $_.TaskPath -like '\GymSystem*' } | ForEach-Object { "tarea $($_.TaskPath)$($_.TaskName) $($_.State)" })
    return (@($items | Sort-Object) -join "`n")
}

function Invoke-Drill {
    param([string]$ResultDirectory, [hashtable]$Environment = @{})
    $effective = @{ TEMP = $drillTemp; TMP = $drillTemp; RUNNER_TEMP = $drillTemp; GYM_BACKUP_ALERT_CONFIG = $null }
    foreach ($k in $Environment.Keys) { $effective[$k] = $Environment[$k] }
    $saved = @{}
    foreach ($k in $effective.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k, 'Process') }
    $ErrorActionPreference = "Continue"
    try {
        foreach ($k in $effective.Keys) { [Environment]::SetEnvironmentVariable($k, $effective[$k], 'Process') }
        $raw = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $drillPs1 -ResultDirectory $ResultDirectory 2>&1
        $code = $LASTEXITCODE
    } finally {
        foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k], 'Process') }
    }
    return [PSCustomObject]@{ ExitCode = $code; Text = (@($raw | ForEach-Object { [string]$_ }) -join "`n") }
}

function Assert-DrillAborts {
    param([string]$Case, [string]$Reason, [string]$Evidence, [string]$PlantedPath, [string]$ResultDirectory, [hashtable]$Environment = @{}, [string]$NotExpected = "")
    $plantedBefore = Get-TreeState -Path $PlantedPath
    $traceBefore = Get-DrillTrace
    $r = Invoke-Drill -ResultDirectory $ResultDirectory -Environment $Environment
    Assert-Check "$Case -> drill aborts with $Reason (exit 3)" ($r.ExitCode -eq 3 -and $r.Text.Contains("DRILL_ABORTED=$Reason") -and $r.Text.Contains($Evidence) -and
        (-not $NotExpected -or -not $r.Text.Contains($NotExpected))) "exit=$($r.ExitCode) out=$($r.Text)"
    $drillFolders = @(Get-ChildItem -LiteralPath $drillTemp -Force | Where-Object { $_.Name -like 'GymBackupDrill_*' -or $_.Name -eq 'backup-drill-results' })
    $changes = @(Compare-Object -CaseSensitive -ReferenceObject @("$plantedBefore`n$traceBefore" -split "`n") -DifferenceObject @("$(Get-TreeState -Path $PlantedPath)`n$(Get-DrillTrace)" -split "`n") |
        ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" })
    $untouched = ($changes.Count -eq 0) -and ($drillFolders.Count -eq 0) -and (-not (Test-Path -LiteralPath $ResultDirectory))
    Assert-Check "$Case -> nothing created, modified or sent" $untouched "carpetasSimulacro=$($drillFolders.Count), resultados=$(Test-Path -LiteralPath $ResultDirectory), cambios=[$($changes -join ' ; ')]"
}

function Register-EventTask {
    # Deshabilitada y con ejecutable inexistente: solo interesa su desencadenador
    param([string]$Name, [string]$Query)
    $trigger = New-CimInstance -ClientOnly -CimClass (Get-CimClass -Namespace "Root/Microsoft/Windows/TaskScheduler" -ClassName "MSFT_TaskEventTrigger")
    $trigger.Enabled = $true
    $trigger.Subscription = "<QueryList><Query Id=`"0`" Path=`"Application`"><Select Path=`"Application`">$Query</Select></Query></QueryList>"
    $null = Register-ScheduledTask -TaskName $Name -TaskPath $taskPath -Trigger $trigger -Action (New-ScheduledTaskAction -Execute "$root\inexistente\aviso.exe") `
        -Settings (New-ScheduledTaskSettingsSet -Disable) -ErrorAction Stop
    $eventTasks.Add($Name)
}

$isAdmin = ([System.Security.Principal.WindowsPrincipal][System.Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host "[FAIL] Requiere PowerShell como Administrador."; exit 1 }

$baseTemp = if (-not [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP) -and (Test-Path -LiteralPath $env:RUNNER_TEMP)) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
$id = [Guid]::NewGuid().ToString("N").Substring(0, 8)
$root = Join-Path $baseTemp "GymDrillGuard_$id"
$drillTemp = Join-Path $root "temp"
$taskName = "GymDrillGuard_$id"
$taskPath = "\GymSystemCI\"
$taskCreated = $false
$eventTasks = New-Object System.Collections.Generic.List[string]

try {
    New-Item -ItemType Directory -Path $drillTemp -Force | Out-Null

    # G1. Variable de entorno hacia una configuracion con correo (carpeta de recogida: un envio dejaria un .eml en $planted)
    $planted = Join-Path $root "env"
    New-Item -ItemType Directory -Path $planted | Out-Null
    $envCfg = Join-Path $planted "produccion.json"
    ([ordered]@{ OutboxDirectory = (Join-Path $planted "bandeja"); Smtp = [ordered]@{ PickupDirectory = (Join-Path $planted "correo"); From = "respaldos@gimnasio.invalid"; To = @("responsable@gimnasio.invalid") } } | ConvertTo-Json -Depth 3) |
        Set-Content -LiteralPath $envCfg -Encoding UTF8
    Assert-DrillAborts -Case "GYM_BACKUP_ALERT_CONFIG set" -Reason "HOST_BACKUP_CONFIGURED" -Evidence "variable GYM_BACKUP_ALERT_CONFIG (Process)" -PlantedPath $planted `
        -ResultDirectory (Join-Path $root "result1") -Environment @{ GYM_BACKUP_ALERT_CONFIG = $envCfg }

    # G2. Bandeja con una alerta previa y JSON implicito
    $fakeProgramData = Join-Path $root "ProgramData"
    $fakeOutbox = Join-Path $fakeProgramData "GymSystem\BackupAlerts"
    New-Item -ItemType Directory -Path $fakeOutbox -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $fakeOutbox "backup-alert_previa.txt") -Value "alerta-previa" -Encoding ASCII
    Copy-Item -LiteralPath $envCfg -Destination (Join-Path $fakeProgramData "GymSystem\backup-alert.json")
    Assert-DrillAborts -Case "ProgramData\GymSystem present" -Reason "HOST_BACKUP_CONFIGURED" -Evidence "carpeta '$fakeProgramData\GymSystem'" -PlantedPath $fakeProgramData `
        -ResultDirectory (Join-Path $root "result2") -Environment @{ ProgramData = $fakeProgramData }

    # G3. Tarea de respaldo fuera de \GymSystem\ (Register-BackupTask admite otro -TaskPath): deshabilitada y con ruta inexistente
    $action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -File `"$root\inexistente\Backup-Database.ps1`""
    $null = Register-ScheduledTask -TaskName $taskName -TaskPath $taskPath -Action $action -Settings (New-ScheduledTaskSettingsSet -Disable)
    $taskCreated = $true
    Assert-DrillAborts -Case "Backup scheduled task registered" -Reason "HOST_BACKUP_CONFIGURED" -Evidence "tarea programada '$taskPath$taskName'" -PlantedPath $planted -ResultDirectory (Join-Path $root "result3")
    Unregister-ScheduledTask -TaskName $taskName -TaskPath $taskPath -Confirm:$false
    $taskCreated = $false

    # G3b. Aviso por evento de Docs/OPERATIONS.md; la tarea de otro origen no debe citarse como indicio
    $otherTask = "GymDrillGuardOther_$id"
    Register-EventTask -Name $otherTask -Query "*[System[Provider[@Name='OtroOrigen'] and EventID=1001]]"
    $eventTask = "GymDrillGuardEvent_$id"
    Register-EventTask -Name $eventTask -Query "*[System[Provider[@Name='GymSystemBackup'] and EventID=1001]]"
    Assert-DrillAborts -Case "Task triggered by GymSystemBackup/1001" -Reason "HOST_BACKUP_CONFIGURED" -Evidence "tarea programada '$taskPath$eventTask'" -NotExpected $otherTask `
        -PlantedPath $planted -ResultDirectory (Join-Path $root "result3b")
    Unregister-ScheduledTask -TaskName $eventTask -TaskPath $taskPath -Confirm:$false

    # G3c. Sin filtro de origen tambien recibiria los eventos sinteticos
    $genericTask = "GymDrillGuardGeneric_$id"
    Register-EventTask -Name $genericTask -Query "*[System[(EventID=1001)]]"
    Assert-DrillAborts -Case "Task triggered by any Application event 1001" -Reason "HOST_BACKUP_CONFIGURED" -Evidence "tarea programada '$taskPath$genericTask'" -NotExpected $otherTask `
        -PlantedPath $planted -ResultDirectory (Join-Path $root "result3c")
    foreach ($n in @($genericTask, $otherTask)) { Unregister-ScheduledTask -TaskName $n -TaskPath $taskPath -Confirm:$false }

    # G3d. Carpeta de programas de 64 bits distinta de %ProgramFiles%, como en PowerShell de 32 bits
    $fakeProgramW6432 = Join-Path $root "ProgramW6432"
    New-Item -ItemType Directory -Path (Join-Path $fakeProgramW6432 "GymSystem\Backup") -Force | Out-Null
    Assert-DrillAborts -Case "64-bit Program Files\GymSystem\Backup present" -Reason "HOST_BACKUP_CONFIGURED" -Evidence "carpeta '$fakeProgramW6432\GymSystem\Backup'" `
        -PlantedPath $fakeProgramW6432 -ResultDirectory (Join-Path $root "result3d") -Environment @{ ProgramW6432 = $fakeProgramW6432 }

    # G4. Resultados dentro de la carpeta del respaldo real (no existe: no debe crearse)
    $cleanProgramData = Join-Path $root "ProgramDataLimpio"
    New-Item -ItemType Directory -Path $cleanProgramData | Out-Null
    Assert-DrillAborts -Case "-ResultDirectory inside ProgramData\GymSystem" -Reason "RESULT_DIRECTORY_OVERLAP" -Evidence "$cleanProgramData\GymSystem" -PlantedPath $cleanProgramData `
        -ResultDirectory (Join-Path $cleanProgramData "GymSystem\BackupAlerts") -Environment @{ ProgramData = $cleanProgramData }
} catch {
    Assert-Check "Unhandled exception guard in test-backup-drill-guard.ps1" $false "$($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
} finally {
    if ($taskCreated) { Unregister-ScheduledTask -TaskName $taskName -TaskPath $taskPath -Confirm:$false -ErrorAction SilentlyContinue }
    foreach ($n in $eventTasks) { Unregister-ScheduledTask -TaskName $n -TaskPath $taskPath -Confirm:$false -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:total -lt 14) { Assert-Check "Minimum executed check count (14)" $false "Solo se ejecutaron $($script:total)." }
Write-Host " Backup Drill Guard Tests Executed: $($script:total) (Passed: $($script:total - $script:failed), Failed: $($script:failed))"
if ($script:failed -gt 0) { exit 1 }
exit 0
